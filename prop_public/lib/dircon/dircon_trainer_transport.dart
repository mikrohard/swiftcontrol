import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:prop/dircon/dircon_framing.dart';
import 'package:prop/transports/trainer_transport.dart';
import 'package:prop/utils/constants.dart';
import 'package:universal_ble/universal_ble.dart';

/// [TrainerTransport] over a DirCon TCP connection, for trainers found on WiFi.
class DirconTrainerTransport extends TrainerTransport {
  DirconTrainerTransport({required String id, required this.host, required this.port}) : _id = id;

  static const _connectTimeout = Duration(seconds: 8);
  static const _requestTimeout = Duration(seconds: 5);

  final String _id;
  final String host;
  final int port;

  Socket? _socket;
  StreamSubscription<Uint8List>? _subscription;
  int _sequence = 0;
  final _pending = <int, Completer<DirconMessage>>{};
  final _notifications = StreamController<({String characteristic, Uint8List value})>.broadcast();

  @override
  String get id => _id;

  @override
  Future<void> connect() async {
    await disconnect();
    final socket = await Socket.connect(host, port, timeout: _connectTimeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    final frames = DirconFrameAccumulator();
    _subscription = socket.listen(
      (bytes) => frames.addBytes(bytes).forEach(_onMessage),
      onError: (Object _) => _onClosed(socket),
      onDone: () => _onClosed(socket),
      cancelOnError: true,
    );
    // Write errors end up here; the listener above already handles the drop.
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) => _onClosed(socket)));
  }

  void _onMessage(DirconMessage message) {
    if (message.msgId == FtmsMdnsConstants.DC_MESSAGE_CHARACTERISTIC_NOTIFICATION) {
      if (message.body.length < DirconCodec.uuidLength) return;
      _notifications.add((
        characteristic: DirconCodec.uuidFromBytes(message.body),
        value: Uint8List.fromList(message.body.sublist(DirconCodec.uuidLength)),
      ));
      return;
    }
    _pending.remove(message.seqNum)?.complete(message);
  }

  void _onClosed(Socket socket) {
    if (!identical(_socket, socket)) return;
    _release();
    onDisconnected?.call();
  }

  void _release() {
    _subscription?.cancel();
    _subscription = null;
    _socket?.destroy();
    _socket = null;
    final pending = List.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(const SocketException('Trainer connection closed'));
    }
  }

  Future<DirconMessage> _request(int msgId, List<int> body) async {
    final socket = _socket;
    if (socket == null) throw const SocketException('Not connected to the trainer');
    _sequence = (_sequence + 1) & 0xFF;
    final sequence = _sequence;
    final completer = Completer<DirconMessage>();
    _pending[sequence] = completer;
    socket.add(DirconMessage(msgId: msgId, seqNum: sequence, respCode: 0, body: body).encode());
    final DirconMessage response;
    try {
      response = await completer.future.timeout(_requestTimeout);
    } finally {
      _pending.remove(sequence);
    }
    if (response.respCode != FtmsMdnsConstants.DC_RC_REQUEST_COMPLETED_SUCCESSFULLY) {
      throw StateError('DirCon request $msgId refused by the trainer (code ${response.respCode})');
    }
    return response;
  }

  @override
  Future<List<BleService>> discoverServices() async {
    final response = await _request(FtmsMdnsConstants.DC_MESSAGE_DISCOVER_SERVICES, const []);
    final services = <BleService>[];
    for (var o = 0; o + DirconCodec.uuidLength <= response.body.length; o += DirconCodec.uuidLength) {
      final uuid = DirconCodec.uuidFromBytes(response.body, o);
      final detail = await _request(
        FtmsMdnsConstants.DC_MESSAGE_DISCOVER_CHARACTERISTICS,
        DirconCodec.uuidToBytes(uuid),
      );
      final characteristics = <BleCharacteristic>[];
      const entry = DirconCodec.uuidLength + 1;
      for (var c = DirconCodec.uuidLength; c + entry <= detail.body.length; c += entry) {
        characteristics.add(
          BleCharacteristic(
            DirconCodec.uuidFromBytes(detail.body, c),
            DirconCodec.decodeProperties(detail.body[c + DirconCodec.uuidLength]),
            [],
          ),
        );
      }
      services.add(BleService(uuid, characteristics));
    }
    return services;
  }

  @override
  Future<Uint8List> read(String service, String characteristic) async {
    final response = await _request(
      FtmsMdnsConstants.DC_MESSAGE_READ_CHARACTERISTIC,
      DirconCodec.uuidToBytes(characteristic),
    );
    return Uint8List.fromList(response.body.skip(DirconCodec.uuidLength).toList());
  }

  @override
  Future<void> write(String service, String characteristic, Uint8List bytes, {bool withoutResponse = false}) =>
      _request(FtmsMdnsConstants.DC_MESSAGE_WRITE_CHARACTERISTIC, [
        ...DirconCodec.uuidToBytes(characteristic),
        ...bytes,
      ]);

  @override
  Future<void> subscribe(String service, String characteristic, {required bool indicate}) =>
      _request(FtmsMdnsConstants.DC_MESSAGE_ENABLE_CHARACTERISTIC_NOTIFICATIONS, [
        ...DirconCodec.uuidToBytes(characteristic),
        1,
      ]);

  @override
  Stream<({String characteristic, Uint8List value})> get notifications => _notifications.stream;

  @override
  Future<void> disconnect() async => _release();
}
