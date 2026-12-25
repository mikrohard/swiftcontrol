import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:prop/emulators/definitions/fitness_bike_definition.dart';
import 'package:prop/transports/trainer_transport.dart';
import 'package:prop/utils/constants.dart';
import 'package:universal_ble/universal_ble.dart';

String hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(' ');
Uint8List unhex(String s) => Uint8List.fromList(s.split(' ').map((b) => int.parse(b, radix: 16)).toList());

const syncRx = FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID_LC;
const syncTx = FtmsMdnsConstants.ZWIFT_SYNC_TX_CHARACTERISTIC_UUID_LC;
const zwiftAsync = FtmsMdnsConstants.ZWIFT_ASYNC_CHARACTERISTIC_UUID_LC;
const controlPoint = FitnessBikeDefinition.FITNESS_MACHINE_CONTROL_POINT_UUID;

/// A trainer that records what it is told, and answers like a real one.
class FakeTrainer implements TrainerTransport {
  FakeTrainer({this.zwift = true, this.ftms = true, this.answersRideOn = true});

  final bool zwift, ftms, answersRideOn;

  /// FTMS result per opcode; success unless listed.
  final ftmsResults = <int, int>{};
  bool failWrites = false;
  final subscribed = <String>[];
  final zwiftWrites = <String>[];
  final ftmsWrites = <String>[];

  late final FitnessBikeDefinition definition = FitnessBikeDefinition(
    connectedDevice: BleDevice(deviceId: 'fake', name: 'Fake'),
    connectedDeviceServices: services,
    data: ValueNotifier(''),
    transport: this,
  );

  List<BleService> get services => [
    if (ftms)
      BleService(FitnessBikeDefinition.FITNESS_MACHINE_SERVICE_UUID, [
        BleCharacteristic(FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID, [CharacteristicProperty.notify], []),
        BleCharacteristic(controlPoint, [CharacteristicProperty.write, CharacteristicProperty.indicate], []),
      ]),
    BleService(FitnessBikeDefinition.CYCLING_POWER_SERVICE_UUID, [
      BleCharacteristic(FitnessBikeDefinition.CYCLING_POWER_MEASUREMENT_UUID, [CharacteristicProperty.notify], []),
    ]),
    if (zwift)
      BleService(FtmsMdnsConstants.ZWIFT_PLAY_SERVICE_UUID, [
        BleCharacteristic(FtmsMdnsConstants.ZWIFT_ASYNC_CHARACTERISTIC_UUID, [CharacteristicProperty.notify], []),
        BleCharacteristic(FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID, [CharacteristicProperty.write], []),
        BleCharacteristic(FtmsMdnsConstants.ZWIFT_SYNC_TX_CHARACTERISTIC_UUID, [CharacteristicProperty.indicate], []),
      ]),
  ];

  @override
  String get id => 'fake';
  @override
  void Function()? onDisconnected;
  @override
  Future<void> connect() async {}
  @override
  Future<void> disconnect() async {}
  @override
  Future<List<BleService>> discoverServices() async => services;
  @override
  Future<Uint8List> read(String service, String characteristic) async => Uint8List(0);
  @override
  Stream<({String characteristic, Uint8List value})> get notifications => const Stream.empty();

  @override
  Future<void> subscribe(String service, String characteristic, {required bool indicate}) async =>
      subscribed.add('$characteristic ${indicate ? 'indicate' : 'notify'}');

  @override
  Future<void> write(String service, String characteristic, Uint8List bytes, {bool withoutResponse = false}) async {
    if (failWrites) throw StateError('link lost');
    if (characteristic == syncRx) {
      zwiftWrites.add(hex(bytes));
      if (answersRideOn && bytes.first == 0x52) {
        scheduleMicrotask(() => definition.onNotification(syncTx, unhex('52 69 64 65 4F 6E 02 00')));
      }
    } else if (characteristic == controlPoint) {
      ftmsWrites.add(hex(bytes));
      final result = ftmsResults[bytes.first] ?? 1;
      scheduleMicrotask(
        () => definition.onNotification(controlPoint, Uint8List.fromList([0x80, bytes.first, result])),
      );
    }
  }
}
