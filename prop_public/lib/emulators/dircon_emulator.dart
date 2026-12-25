import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/definitions/composite_ble_definition.dart';
import 'package:prop/emulators/definitions/fitness_bike_definition.dart';
import 'package:prop/emulators/definitions/proxy_bike_definition.dart';
import 'package:prop/emulators/definitions/zwift_click_definition.dart';
import 'package:prop/emulators/definitions/zwift_emulator_definition.dart';
import 'package:prop/emulators/transporter/bluetooth_transporter.dart';
import 'package:prop/emulators/transporter/network_transporter.dart';
import 'package:prop/emulators/transporter/shared_peripheral.dart';
import 'package:prop/mdns/service_advertiser.dart';
import 'package:prop/utils/network_address.dart';
import 'package:prop/utils/resilient_tcp_server.dart';
import 'package:prop/utils/self_advertisement_registry.dart';
import 'package:prop/utils/serialized_lifecycle.dart';
import 'package:prop/utils/shared.dart';

enum RetrofitMode {
  proxy,
  wifi,
  bluetooth;

  String get label => switch (this) {
    RetrofitMode.proxy => 'Proxy',
    RetrofitMode.wifi => 'Virtual Shifting (WiFi)',
    RetrofitMode.bluetooth => 'Virtual Shifting (Bluetooth)',
  };
}

/// The port Wahoo's own trainers serve DirCon on.
const int kWahooDirconStandardPort = 36866;

int _portNumberIterator = 36868;

/// Test seam: rebase the TCP port iterator.
@visibleForTesting
void debugSetDirconPortBase(int base) => _portNumberIterator = base;

/// Serves the attached definitions as one trainer: over the network (DirCon,
/// announced over mDNS) or as a Bluetooth peripheral.
class DirconEmulator {
  /// [preferredPort] pins the TCP port the emulator asks its server to bind
  /// first. Left unset it auto-assigns a distinct port so concurrent
  /// instances don't pile onto one.
  DirconEmulator({int? preferredPort}) : _ownPort = preferredPort ?? _portNumberIterator++;

  static const _serviceType = '_wahoo-fitness-tnp._tcp';

  final int _ownPort;

  /// Serve on the standard DirCon port instead of this instance's own port
  /// while it returns true.
  bool Function()? preferStandardPort;

  /// The port this emulator prefers for its DirCon TCP server. The port it
  /// *actually* bound is [boundPort] (may differ after fallback).
  int get preferredPort => (preferStandardPort?.call() ?? false) ? kWahooDirconStandardPort : _ownPort;

  /// Forces the TCP listener to IPv4 only while it returns true.
  bool Function()? forceIPv4;

  /// Overrides the advertised peripheral / service name.
  String? Function()? advertisementNameOverride;

  /// Advertises 16-bit service UUIDs in their bare form while it returns true.
  bool Function()? bareShortServiceUuids;

  final ValueNotifier<bool> isStarted = ValueNotifier(false);
  final ValueNotifier<bool> isConnected = ValueNotifier(false);
  final ValueNotifier<String> data = ValueNotifier('');

  final ValueNotifier<String?> _localAddressN = ValueNotifier<String?>(null);
  ValueListenable<String?> get localAddress => _localAddressN;

  int? get boundPort => (_server?.isRunning ?? false) ? _server!.boundPort : null;

  /// All child definitions exposed by this emulator share a single transport
  /// via this composite.
  final CompositeBleDefinition composite = CompositeBleDefinition();

  /// Callback deciding whether the emulator should advertise on session start.
  bool Function()? shouldAdvertise;

  /// Returns the connected trainer-app name (e.g. "Rouvy", "Zwift").
  String? Function()? trainerApp;

  /// Unused: the open build has no trial.
  bool Function()? isTrial;

  /// Returns the connected device's display name.
  String? Function()? deviceName;

  String get advertisementName {
    if (advertisementNameOverride?.call() case final name?) return name;
    final trainer = deviceName?.call();
    return trainer == null ? 'BikeControl' : '$trainer - BikeControl';
  }

  /// The name the Bluetooth bridge advertises under, once it advertises.
  ValueListenable<String?> get bluetoothLocalName => SharedPeripheral.localName;

  final _lifecycle = SerializedLifecycle();
  RetrofitMode _mode = RetrofitMode.wifi;
  Map<String, Uint8List> Function() _txt = () => const {};

  ResilientTcpServer? _server;
  NetworkTransporter? _network;
  BluetoothTransporter? _bluetooth;
  ServiceAdvertisement? _advertisement;
  ({String name, int port})? _selfEntry;

  /// Hands a frame from the trainer to its definition. [from] is that
  /// definition; without one only a passthrough takes it, as the frame may be
  /// a controller's.
  bool processCharacteristic(String characteristic, Uint8List bytes, {FitnessBikeDefinition? from}) {
    if (from != null) {
      from.onNotification(characteristic, bytes);
      return true;
    }
    for (final child in composite.children) {
      if (child is! ProxyBikeDefinition || child is ZwiftClickDefinition || child is ZwiftEmulatorDefinition) continue;
      child.onNotification(characteristic, bytes);
      return true;
    }
    return false;
  }

  Future<void> startServer({
    required RetrofitMode mode,
    Map<String, Uint8List> mdnsTxt = const {},
    Map<String, Uint8List> Function()? mdnsTxtBuilder,
  }) => _lifecycle.run(() async {
    _mode = mode;
    _txt = mdnsTxtBuilder ?? () => mdnsTxt;
    await _stop();
    await _start();
  });

  Future<void> _start() async {
    if (hasNothingToServe) {
      Logger.event('Trainer bridge: nothing to serve, not starting');
      return;
    }
    try {
      _mode == RetrofitMode.bluetooth ? await _startBluetooth() : await _startNetwork();
    } catch (_) {
      await _stop();
      rethrow;
    }
    isStarted.value = true;
    _subscribeTrainers();
  }

  Future<void> _startNetwork() async {
    final address =
        await AdvertisedAddressPicker.pick() ??
        (AdvertisedAddressPicker.loopbackFallback() ? InternetAddress.loopbackIPv4 : null);
    if (address == null) throw StateError('No network connection');
    final server = _server = ResilientTcpServer(
      preferredPort: preferredPort,
      forceIPv4: forceIPv4?.call() ?? false,
      label: 'Trainer bridge',
      owner: this,
      onClientConnected: (socket) {
        _network = NetworkTransporter(socket: socket, definition: composite);
        isConnected.value = true;
      },
      onData: (socket, data) {
        final network = _network;
        if (identical(network?.socket, socket)) network!.handleIncomingData(data);
      },
      onClientLeft: (socket) {
        if (!identical(_network?.socket, socket)) return;
        _network = null;
        composite.transporter = null;
      },
      onClientDisconnected: () => isConnected.value = false,
    );
    await server.start();
    _localAddressN.value = address.address;
    if (shouldAdvertise?.call() ?? true) await _advertise(address);
  }

  Future<void> _advertise(InternetAddress address) async {
    final name = advertisementName;
    final port = _server!.boundPort;
    _advertisement = await ServiceAdvertiser.instance.register(
      AdvertisedService(
        name: name,
        type: _serviceType,
        port: port,
        address: address,
        txt: {'ble-service-uuids': Uint8List.fromList(_serviceList.codeUnits), ..._txt()},
      ),
    );
    _selfEntry = (name: name, port: port);
    SelfAdvertisementRegistry.instance.add(name: name, port: port);
  }

  /// "0x1826,0x1818", or without the prefix for the apps that want it so.
  String get _serviceList {
    final prefix = (bareShortServiceUuids?.call() ?? false) ? '' : '0x';
    return composite.advertiseServiceUUIDs
        .map((uuid) {
          final full = SharedPeripheral.normalize(uuid);
          final isShort = full.startsWith('0000') && full.endsWith('-0000-1000-8000-00805f9b34fb');
          return isShort ? '$prefix${full.substring(4, 8).toUpperCase()}' : full;
        })
        .join(',');
  }

  Future<void> _startBluetooth() async {
    final bluetooth = _bluetooth = BluetoothTransporter(definition: composite, advertisementName: advertisementName);
    bluetooth.hasSubscribers.addListener(_mirrorSubscribers);
    await bluetooth.start(advertise: shouldAdvertise?.call() ?? true);
  }

  void _mirrorSubscribers() => isConnected.value = _bluetooth?.hasSubscribers.value ?? false;

  void _subscribeTrainers() {
    for (final trainer in composite.children.whereType<FitnessBikeDefinition>()) {
      trainer.subscribeToTrainer();
    }
  }

  Future<void> stop() => _lifecycle.run(_stop);

  Future<void> _stop() async {
    await _withdraw();
    final server = _server;
    final bluetooth = _bluetooth;
    _server = null;
    _bluetooth = null;
    _network = null;
    bluetooth?.hasSubscribers.removeListener(_mirrorSubscribers);
    composite.transporter = null;
    isStarted.value = false;
    isConnected.value = false;
    _localAddressN.value = null;
    await server?.stop();
    try {
      await bluetooth?.stop();
    } catch (e) {
      Logger.warn('Trainer bridge: stopping Bluetooth failed: $e');
    }
  }

  Future<void> _withdraw() async {
    final entry = _selfEntry;
    _selfEntry = null;
    if (entry != null) SelfAdvertisementRegistry.instance.remove(name: entry.name, port: entry.port);
    final advertisement = _advertisement;
    _advertisement = null;
    try {
      await advertisement?.unregister();
    } catch (e) {
      Logger.warn('Trainer bridge: withdrawing the announcement failed: $e');
    }
  }

  /// Starts the running bridge again, e.g. under a new name. The app has to
  /// connect again.
  Future<void> restart() => _lifecycle.run(() async {
    if (!isStarted.value) return;
    await _stop();
    await _start();
  });

  /// Drops the app's connection; it reconnects on its own.
  void reconnect() => _server?.dropClient();

  Future<void> pauseAdvertising() => _lifecycle.run(() async {
    await _withdraw();
    await _bluetooth?.stopAdvertising();
  });

  Future<void> debug() async {}

  BleDefinition? get activeDefinition => composite;

  /// Whether the composite holds nothing a trainer app would connect for.
  bool get hasNothingToServe => composite.serviceUUIDs.isEmpty;

  /// Attach [def] as a child of this emulator's [composite]. A running bridge
  /// restarts when that changes its services.
  Future<void> attachDefinition(BleDefinition def) => _changeComposite(() {
    if (def is ZwiftClickDefinition) {
      final emulated = composite.firstOfType<ZwiftEmulatorDefinition>();
      if (emulated != null) composite.detach(emulated);
    }
    composite.attach(def);
  });

  /// Detach [def] from this emulator's [composite]. The bridge stops with the
  /// last definition that offers anything.
  Future<void> detachDefinition(BleDefinition def) => _changeComposite(() => composite.detach(def));

  /// Changes the children right away; only following up on a running bridge
  /// takes its turn.
  Future<void> _changeComposite(void Function() change) {
    final before = composite.serviceUUIDs;
    change();
    return _lifecycle.run(() async {
      if (!isStarted.value) return;
      if (listEquals(before, composite.serviceUUIDs)) return _subscribeTrainers();
      await _stop();
      await _start();
    });
  }

  FitnessBikeDefinition? get fitnessBike => composite.firstOfType<FitnessBikeDefinition>();

  @visibleForTesting
  void debugSetActiveDefinition(BleDefinition def) {
    for (final c in List<BleDefinition>.from(composite.children)) {
      composite.detach(c);
    }
    composite.attach(def);
  }

  @visibleForTesting
  void debugSetTransporter(NetworkTransporter transporter) => _network = transporter;
}
