import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:prop/transports/trainer_transport.dart';
import 'package:prop/utils/ble_connection_options.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// [TrainerTransport] over Bluetooth, through UniversalBle.
class BleTrainerTransport extends TrainerTransport {
  BleTrainerTransport(this.deviceId);

  final String deviceId;

  @override
  String get id => deviceId;

  @override
  Future<void> connect() async {
    await UniversalBle.connect(deviceId, platformConfig: bleConnectionPlatformConfig());
    if (kIsWeb) return;
    try {
      await UniversalBle.requestMtu(deviceId, 517);
    } catch (e) {
      Logger.warn('Trainer: MTU request failed: $e');
    }
  }

  @override
  Future<List<BleService>> discoverServices() => UniversalBle.discoverServices(deviceId);

  @override
  Future<Uint8List> read(String service, String characteristic) => UniversalBle.read(deviceId, service, characteristic);

  @override
  Future<void> write(String service, String characteristic, Uint8List bytes, {bool withoutResponse = false}) =>
      UniversalBle.write(deviceId, service, characteristic, bytes, withoutResponse: withoutResponse);

  @override
  Future<void> subscribe(String service, String characteristic, {required bool indicate}) => indicate
      ? UniversalBle.subscribeIndications(deviceId, service, characteristic)
      : UniversalBle.subscribeNotifications(deviceId, service, characteristic);

  /// Always empty: the app's one `UniversalBle.onValueChange` handler already
  /// delivers every Bluetooth notification to its device.
  @override
  Stream<({String characteristic, Uint8List value})> get notifications => const Stream.empty();

  @override
  Future<void> disconnect() => UniversalBle.disconnect(deviceId);
}
