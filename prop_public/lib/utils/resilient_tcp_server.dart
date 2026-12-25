import 'dart:async';
import 'dart:io';

import 'package:prop/utils/serialized_lifecycle.dart';
import 'package:prop/utils/shared.dart';

/// One client connection, for the support diagnostics.
class TcpConnectionLogEntry {
  TcpConnectionLogEntry({required this.at, required this.server, required this.port, required this.remote});

  final DateTime at;
  final String server;
  final int port;
  final String remote;

  DateTime? closedAt;
  int bytesReceived = 0;
  String? note;
}

/// A small TCP server for trainer apps: listens on IPv6 and IPv4, walks to the
/// next port when its own is taken, and lets a reconnecting client replace a
/// stale connection.
class ResilientTcpServer {
  ResilientTcpServer({
    required this.preferredPort,
    this.portAttempts = 5,
    this.forceIPv4 = false,
    this.allowConcurrentClients = false,
    this.maxConcurrentClients = 8,
    this.label,
    this.owner,
    required this.onClientConnected,
    required this.onData,
    required this.onClientDisconnected,
    this.onClientLeft,
  }) : assert(portAttempts >= 1),
       assert(maxConcurrentClients >= 1);

  final int preferredPort;
  final int portAttempts;
  final bool forceIPv4;
  final bool allowConcurrentClients;
  final int maxConcurrentClients;
  final String? label;

  /// Whoever this server serves on behalf of — the emulator instance, or a
  /// stable key. Compared with `==`.
  final Object? owner;

  /// Every currently-running server, for the diagnostics block.
  static final List<ResilientTcpServer> activeServers = [];

  static const _connectionLogLimit = 30;
  static final List<TcpConnectionLogEntry> _connectionLog = [];

  /// Recent client connections, oldest first.
  static List<TcpConnectionLogEntry> get connectionLog => List.unmodifiable(_connectionLog);

  /// Binds every running server's listeners again, on the same port. For when
  /// the OS dropped the sockets of a suspended app.
  static Future<void> rebindAllListeners() async {
    for (final server in List.of(activeServers)) {
      await server._lifecycle.run(server._rebind);
    }
  }

  final void Function(Socket socket) onClientConnected;
  final void Function(Socket socket, List<int> data) onData;

  /// The last client went away.
  final void Function() onClientDisconnected;

  /// One client went away, while others may remain.
  final void Function(Socket socket)? onClientLeft;

  final _lifecycle = SerializedLifecycle();
  ServerSocket? _listener;
  final _clients = <Socket>[];
  final _probes = <({String address, int port, DateTime until})>[];

  bool get isRunning => _listener != null;
  bool get hasClient => _clients.isNotEmpty;
  Socket? get client => _clients.isEmpty ? null : _clients.last;
  int get boundPort => _listener?.port ?? preferredPort;

  Future<void> start() => _lifecycle.run(() async {
    if (isRunning) return;
    if (owner != null) {
      for (final other in List.of(activeServers)) {
        if (!identical(other, this) && other.owner == owner) await other.stop();
      }
    }
    Object? lastError;
    for (var i = 0; i < portAttempts; i++) {
      try {
        await _bind(preferredPort == 0 ? 0 : preferredPort + i);
        activeServers.add(this);
        return;
      } on SocketException catch (e) {
        lastError = e;
        Logger.warn('${label ?? 'TCP server'}: port ${preferredPort + i} unavailable: $e');
      }
    }
    throw lastError!;
  });

  Future<void> _bind(int port) async {
    ServerSocket listener;
    if (forceIPv4) {
      listener = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    } else {
      try {
        // Dual stack: takes IPv4 clients too.
        listener = await ServerSocket.bind(InternetAddress.anyIPv6, port);
      } on SocketException {
        listener = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      }
    }
    _listener = listener;
    listener.listen(_onClient, onError: (Object e) => Logger.warn('${label ?? 'TCP server'}: $e'));
  }

  Future<void> _rebind() async {
    final old = _listener;
    if (old == null) return;
    final port = old.port;
    await old.close();
    _listener = null;
    try {
      await _bind(port);
    } catch (_) {
      activeServers.remove(this);
      rethrow;
    }
  }

  bool _isProbe(Socket socket) {
    final now = DateTime.now();
    _probes.removeWhere((p) => p.until.isBefore(now));
    final index = _probes.indexWhere((p) => p.port == socket.remotePort);
    if (index < 0) return false;
    _probes.removeAt(index);
    return true;
  }

  void _onClient(Socket socket) {
    if (_isProbe(socket)) {
      socket.destroy();
      return;
    }
    if (allowConcurrentClients && _clients.length >= maxConcurrentClients) {
      socket.destroy();
      return;
    }
    if (!allowConcurrentClients) {
      // A client that comes back is the same app after a drop we have not
      // noticed yet: the new connection wins.
      for (final stale in List.of(_clients)) {
        _clients.remove(stale);
        onClientLeft?.call(stale);
        stale.destroy();
      }
    }
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Already gone; the listener below reports it.
    }
    final entry = TcpConnectionLogEntry(
      at: DateTime.now(),
      server: label ?? 'TCP server',
      port: boundPort,
      remote: '${socket.remoteAddress.address}:${socket.remotePort}',
    );
    _connectionLog.add(entry);
    if (_connectionLog.length > _connectionLogLimit) _connectionLog.removeAt(0);

    _clients.add(socket);
    void left() {
      entry.closedAt ??= DateTime.now();
      _onClientGone(socket);
    }

    unawaited(socket.done.then<void>((_) {}, onError: (Object _) => left()));
    socket.listen(
      (data) {
        entry.bytesReceived += data.length;
        if (_clients.contains(socket)) onData(socket, data);
      },
      onError: (Object _) => left(),
      onDone: left,
      cancelOnError: true,
    );
    onClientConnected(socket);
  }

  void _onClientGone(Socket socket) {
    socket.destroy();
    if (!_clients.remove(socket)) return;
    onClientLeft?.call(socket);
    if (_clients.isEmpty) onClientDisconnected();
  }

  /// Announces that this process is about to open a throwaway TCP connection
  /// to its own server, so the next matching accepted socket is ignored.
  void expectProbe({
    required String address,
    required int sourcePort,
    Duration validity = const Duration(seconds: 5),
  }) => _probes.add((address: address, port: sourcePort, until: DateTime.now().add(validity)));

  void dropClient() {
    for (final socket in List.of(_clients)) {
      _onClientGone(socket);
    }
  }

  Future<void> stop() => _lifecycle.run(() async {
    final listener = _listener;
    _listener = null;
    activeServers.remove(this);
    dropClient();
    await listener?.close();
  });
}
