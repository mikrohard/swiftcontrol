import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/definitions/fitness_bike_definition.dart';
import 'package:prop/transports/ble_trainer_transport.dart';
import 'package:prop/transports/trainer_transport.dart';
import 'package:prop/utils/cps_measurement.dart';
import 'package:prop/utils/indoor_bike_data.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// Passes a device's own services on to the app unchanged, and reads the
/// measurements going by.
class ProxyBikeDefinition extends BleDefinition {
  final BleDevice device;
  final List<BleService> services;
  final ValueNotifier<String> data;

  /// Upstream I/O transport. Defaults to BLE via the device's id.
  final TrainerTransport transport;

  ProxyBikeDefinition({
    required this.services,
    required this.device,
    required this.data,
    TrainerTransport? transport,
  }) : transport = transport ?? BleTrainerTransport(device.deviceId);

  final ValueNotifier<int?> powerW = ValueNotifier(null);
  final ValueNotifier<int?> heartRateBpm = ValueNotifier(null);
  final ValueNotifier<int?> cadenceRpm = ValueNotifier(null);
  final ValueNotifier<double?> speedKph = ValueNotifier(null);

  static String _normalize(String uuid) => BleUuidParser.string(uuid).toLowerCase();

  /// Generic Access and Generic Attribute belong to the host's own stack.
  static const _hostServices = {
    '00001800-0000-1000-8000-00805f9b34fb',
    '00001801-0000-1000-8000-00805f9b34fb',
  };

  @override
  List<String> get serviceUUIDs => [
    for (final s in services)
      if (!_hostServices.contains(_normalize(s.uuid))) _normalize(s.uuid),
  ];

  static const _advertised = {
    FitnessBikeDefinition.FITNESS_MACHINE_SERVICE_UUID,
    FitnessBikeDefinition.CYCLING_POWER_SERVICE_UUID,
    '0000180d-0000-1000-8000-00805f9b34fb', // Heart Rate
    '00001816-0000-1000-8000-00805f9b34fb', // Cycling Speed and Cadence
  };

  @override
  List<String> get advertiseServiceUUIDs => serviceUUIDs.where(_advertised.contains).toList();

  @override
  List<BleCharacteristic> getCharacteristics(String serviceUUID) {
    final wanted = _normalize(serviceUUID);
    for (final service in services) {
      if (_normalize(service.uuid) == wanted) return service.characteristics;
    }
    return const [];
  }

  ({String service, BleCharacteristic characteristic})? _find(String characteristicUUID) {
    final wanted = _normalize(characteristicUUID);
    for (final service in services) {
      for (final c in service.characteristics) {
        if (_normalize(c.uuid) == wanted) return (service: service.uuid, characteristic: c);
      }
    }
    return null;
  }

  @override
  Future<Uint8List>? onReadRequest(String characteristicUUID) {
    final target = _find(characteristicUUID);
    return target == null ? null : transport.read(target.service, target.characteristic.uuid);
  }

  void _log(String action, Object error) => Logger.warn('Proxy: $action failed: $error');

  @override
  void onWriteRequest(String characteristicUUID, List<int> characteristicData) {
    final target = _find(characteristicUUID);
    if (target == null) return;
    unawaited(
      transport
          .write(
            target.service,
            target.characteristic.uuid,
            Uint8List.fromList(characteristicData),
            withoutResponse: !target.characteristic.properties.contains(CharacteristicProperty.write),
          )
          .then((_) {}, onError: (Object e) => _log('write to $characteristicUUID', e)),
    );
  }

  final _subscribed = <String>{};

  @override
  void onEnableNotificationRequest(String characteristicUUID) {
    final target = _find(characteristicUUID);
    if (target == null || !_subscribed.add(_normalize(characteristicUUID))) return;
    final properties = target.characteristic.properties;
    unawaited(
      transport
          .subscribe(
            target.service,
            target.characteristic.uuid,
            indicate:
                properties.contains(CharacteristicProperty.indicate) &&
                !properties.contains(CharacteristicProperty.notify),
          )
          .then(
            (_) {},
            onError: (Object e) {
              _subscribed.remove(_normalize(characteristicUUID));
              _log('subscribe to $characteristicUUID', e);
            },
          ),
    );
  }

  CpsMeasurement? _lastCps;

  @override
  void onNotification(String characteristic, Uint8List bytes) {
    if (_find(characteristic) == null) return;
    sendCharacteristicNotification(characteristic, bytes);
    switch (_normalize(characteristic)) {
      case FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID:
        final sample = IndoorBikeData.parse(bytes);
        powerW.value = sample?.powerW ?? powerW.value;
        cadenceRpm.value = sample?.cadenceRpm ?? cadenceRpm.value;
        speedKph.value = sample?.speedKph ?? speedKph.value;
        heartRateBpm.value = sample?.heartRateBpm ?? heartRateBpm.value;
      case FitnessBikeDefinition.CYCLING_POWER_MEASUREMENT_UUID:
        final sample = CpsMeasurement.parse(bytes);
        if (sample == null) return;
        final last = _lastCps;
        _lastCps = sample;
        powerW.value = sample.powerWatts;
        if (last != null) cadenceRpm.value = cpsCadenceRpm(last, sample) ?? cadenceRpm.value;
      case FitnessBikeDefinition.HEART_RATE_MEASUREMENT_UUID:
        if (bytes.length >= 2) heartRateBpm.value = bytes[1];
      default:
        return;
    }
    data.value = '${powerW.value ?? '--'} W · ${cadenceRpm.value ?? '--'} rpm';
  }
}
