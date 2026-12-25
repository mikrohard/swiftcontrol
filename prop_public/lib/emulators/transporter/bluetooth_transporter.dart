import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/transporter/shared_peripheral.dart';
import 'package:prop/emulators/transporter/transporter.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// Exposes a [BleDefinition] over native BLE peripheral mode.
class BluetoothTransporter extends Transporter {
  BluetoothTransporter({required super.definition, this.advertisementName = 'BikeControl Virtual'});

  final String advertisementName;

  static const _role = 'trainer-bridge';
  static const _readyTimeout = Duration(seconds: 10);

  final ValueNotifier<bool> _hasSubscribersNotifier = ValueNotifier<bool>(false);

  /// Flips true once a central subscribes to a notifiable characteristic.
  ValueListenable<bool> get hasSubscribers => _hasSubscribersNotifier;

  final _hosted = <String>[];
  final _characteristics = <String>{};
  final _subscriptions = <(String device, String characteristic)>{};
  final _readHandlers = <String, OnPeripheralReadRequest>{};
  final _writeHandlers = <String, OnPeripheralWriteRequest>{};
  final _readValues = <String, Uint8List>{};
  final _listeners = <StreamSubscription<Object?>>[];
  bool _started = false;

  Future<void> _waitUntilReady() async {
    final deadline = DateTime.now().add(_readyTimeout);
    while (true) {
      switch (await UniversalBlePeripheral.getAvailabilityState()) {
        case PeripheralReadinessState.ready:
          return;
        case PeripheralReadinessState.unauthorized:
          throw const BluetoothPeripheralUnauthorizedException();
        case PeripheralReadinessState.unsupported:
          throw UnsupportedError('This device cannot act as a Bluetooth trainer');
        case final state:
          if (DateTime.now().isAfter(deadline)) throw StateError('Bluetooth is not ready (${state.name})');
          await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  }

  Future<void> start({bool advertise = true}) async {
    await _waitUntilReady();
    _started = true;
    _listeners.addAll([
      UniversalBlePeripheral.characteristicSubscriptionStream.listen(_onSubscription),
      UniversalBlePeripheral.connectionStateStream.listen((e) {
        if (!e.connected) _dropSubscriptions((s) => s.$1 == e.deviceId);
      }),
    ]);
    await SharedPeripheral.clearUnprotectedServices();
    for (final service in definition.serviceUUIDs) {
      await _host(service);
    }
    if (advertise) await startAdvertising();
  }

  Future<void> _host(String service) async {
    final characteristics = definition.getCharacteristics(service);
    for (final c in characteristics) {
      final uuid = SharedPeripheral.normalize(c.uuid);
      _characteristics.add(uuid);
      if (c.properties.contains(CharacteristicProperty.read)) {
        // The peripheral API wants the value at once, so it is fetched here.
        try {
          _readValues[uuid] = await definition.onReadRequest(c.uuid) ?? Uint8List(0);
        } catch (e) {
          Logger.warn('Bluetooth bridge: reading $uuid failed: $e');
        }
        PeripheralReadRequestResult? onRead(String device, String characteristic, int offset, Uint8List? value) {
          final stored = _readValues[uuid] ?? Uint8List(0);
          return PeripheralReadRequestResult(
            value: offset <= 0 ? stored : Uint8List.sublistView(stored, offset.clamp(0, stored.length)),
          );
        }

        _readHandlers[uuid] = onRead;
        SharedPeripheral.setReadHandler(uuid, onRead);
      }
      if (c.properties.contains(CharacteristicProperty.write) ||
          c.properties.contains(CharacteristicProperty.writeWithoutResponse)) {
        PeripheralWriteRequestResult? onWrite(String device, String characteristic, int offset, Uint8List? value) {
          // After the write is answered: its result is an indication that has
          // to follow.
          if (value != null) scheduleMicrotask(() => definition.onWriteRequest(c.uuid, value));
          return PeripheralWriteRequestResult();
        }

        _writeHandlers[uuid] = onWrite;
        SharedPeripheral.setWriteHandler(uuid, onWrite);
      }
    }
    await UniversalBlePeripheral.addService(
      BlePeripheralService(
        uuid: service,
        characteristics: [
          for (final c in characteristics)
            BlePeripheralCharacteristic(
              uuid: c.uuid,
              properties: c.properties,
              permissions: [
                if (c.properties.contains(CharacteristicProperty.read)) PeripheralAttributePermission.readable,
                if (c.properties.contains(CharacteristicProperty.write) ||
                    c.properties.contains(CharacteristicProperty.writeWithoutResponse))
                  PeripheralAttributePermission.writeable,
              ],
            ),
        ],
      ),
    );
    _hosted.add(service);
  }

  void _onSubscription(BlePeripheralCharacteristicSubscriptionChanged event) {
    final uuid = SharedPeripheral.normalize(event.characteristicId);
    if (!_characteristics.contains(uuid)) return;
    if (!event.isSubscribed) return _dropSubscriptions((s) => s == (event.deviceId, uuid));
    _subscriptions.add((event.deviceId, uuid));
    _hasSubscribersNotifier.value = true;
    definition.onEnableNotificationRequest(uuid);
  }

  void _dropSubscriptions(bool Function((String, String)) test) {
    _subscriptions.removeWhere(test);
    _hasSubscribersNotifier.value = _subscriptions.isNotEmpty;
  }

  Future<void> startAdvertising() async {
    if (!_started) return;
    final own = definition.advertiseServiceUUIDs;
    SharedPeripheral.setAdvertisedServices(
      _role,
      own,
      readvertise: startAdvertising,
      localName: advertisementName,
    );
    await SharedPeripheral.ensureOthersHosted(_role);
    await UniversalBlePeripheral.stopAdvertising();
    if (!_started) return;
    final services = SharedPeripheral.fitPacket(
      await SharedPeripheral.hostedOnWindows(SharedPeripheral.advertisedServices(_role, own)),
      inScanResponse: true,
    );
    SharedPeripheral.willAdvertise(_role);
    await UniversalBlePeripheral.startAdvertising(
      services: services,
      // Windows takes no name in an advertisement.
      localName: !kIsWeb && defaultTargetPlatform == TargetPlatform.windows ? null : advertisementName,
      platformConfig: PeripheralPlatformConfig(
        android: PeripheralAndroidOptions(addServicesInScanResponse: true),
      ),
    );
  }

  Future<void> stopAdvertising() async {
    SharedPeripheral.removeAdvertisedServices(_role);
    await UniversalBlePeripheral.stopAdvertising();
    await SharedPeripheral.readvertiseOthers(_role);
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    for (final listener in _listeners) {
      await listener.cancel();
    }
    _listeners.clear();
    _dropSubscriptions((_) => true);
    _readHandlers.forEach(SharedPeripheral.removeReadHandler);
    _writeHandlers.forEach(SharedPeripheral.removeWriteHandler);
    _readHandlers.clear();
    _writeHandlers.clear();
    // The advertisement first: Windows fails one whose service is gone.
    SharedPeripheral.removeAdvertisedServices(_role);
    await UniversalBlePeripheral.stopAdvertising();
    for (final service in _hosted) {
      await UniversalBlePeripheral.removeService(service);
    }
    _hosted.clear();
    _characteristics.clear();
    await SharedPeripheral.readvertiseOthers(_role);
  }

  @override
  void sendCharacteristicNotification(String characteristicUUID, List<int> data, {int responseCode = 1}) {
    final uuid = SharedPeripheral.normalize(characteristicUUID);
    if (!_started || !_subscriptions.any((s) => s.$2 == uuid)) return;
    unawaited(
      UniversalBlePeripheral.updateCharacteristicValue(
        characteristicId: uuid,
        value: Uint8List.fromList(data),
      ).then((_) {}, onError: (Object e) => Logger.warn('Bluetooth bridge: notify failed: $e')),
    );
  }

  @override
  void dispose() => unawaited(stop());
}

/// The platform refuses the BLE peripheral role (on Android: no
/// BLUETOOTH_ADVERTISE permission).
class BluetoothPeripheralUnauthorizedException implements Exception {
  const BluetoothPeripheralUnauthorizedException();

  @override
  String toString() => 'Bluetooth advertise permission not granted';
}
