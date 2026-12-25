// The whole bridge over real sockets: a DirCon "trainer app" on one side, a
// DirCon trainer on the other, BikeControl's emulator in between.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prop/dircon/dircon_trainer_transport.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/definitions/fitness_bike_definition.dart';
import 'package:prop/emulators/definitions/proxy_bike_definition.dart';
import 'package:prop/emulators/dircon_emulator.dart';
import 'package:prop/emulators/transporter/network_transporter.dart';
import 'package:prop/mdns/service_advertiser.dart';
import 'package:prop/utils/network_address.dart';
import 'package:prop/utils/resilient_tcp_server.dart';
import 'package:prop/utils/self_advertisement_registry.dart';
import 'package:universal_ble/universal_ble.dart';

import 'fake_trainer.dart';

class _Advertiser implements ServiceAdvertiser {
  final active = <AdvertisedService>[];
  @override
  ValueListenable<String?> get advertisedAddress => ServiceAdvertiser.untrackedAddress;
  @override
  Future<ServiceAdvertisement> register(AdvertisedService service) async {
    active.add(service);
    return _Advertisement(() => active.remove(service));
  }
}

class _Advertisement implements ServiceAdvertisement {
  _Advertisement(this._onUnregister);
  final void Function() _onUnregister;
  @override
  Future<void> unregister() async => _onUnregister();
}

/// The far-side trainer's GATT: serves [FakeTrainer]'s services and logic.
class _TrainerGatt extends BleDefinition {
  _TrainerGatt(this.fake);
  final FakeTrainer fake;
  @override
  List<String> get serviceUUIDs => fake.services.map((s) => s.uuid).toList();
  @override
  List<String> get advertiseServiceUUIDs => serviceUUIDs;
  @override
  List<BleCharacteristic> getCharacteristics(String serviceUUID) =>
      fake.services.firstWhere((s) => s.uuid.toLowerCase() == serviceUUID.toLowerCase()).characteristics;
  @override
  void onNotification(String characteristic, Uint8List bytes) {}
  @override
  void onWriteRequest(String characteristicUUID, List<int> characteristicData) {
    final uuid = characteristicUUID.toLowerCase();
    if (uuid == syncRx) {
      fake.zwiftWrites.add(hex(characteristicData));
      if (characteristicData.first == 0x52) sendCharacteristicNotification(syncTx, unhex('52 69 64 65 4F 6E 02 00'));
    } else if (uuid == controlPoint) {
      fake.ftmsWrites.add(hex(characteristicData));
      sendCharacteristicNotification(controlPoint, [0x80, characteristicData.first, 1]);
    }
  }
}

Future<void> until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late _Advertiser advertiser;
  setUp(() {
    ServiceAdvertiser.instance = advertiser = _Advertiser();
    AdvertisedAddressPicker.loopbackFallback = () => true;
  });
  tearDown(() => AdvertisedAddressPicker.loopbackFallback = () => false);

  test('app → bridge → trainer and back', () async {
    // The trainer.
    final gatt = _TrainerGatt(FakeTrainer());
    NetworkTransporter? link;
    final server = ResilientTcpServer(
      preferredPort: 0,
      onClientConnected: (s) => link = NetworkTransporter(socket: s, definition: gatt),
      onData: (_, d) => link!.handleIncomingData(d),
      onClientDisconnected: () => link = null,
    );
    await server.start();
    addTearDown(server.stop);

    // The bridge.
    final upstream = DirconTrainerTransport(id: 'dircon://T', host: '127.0.0.1', port: server.boundPort);
    await upstream.connect();
    addTearDown(upstream.disconnect);
    final services = await upstream.discoverServices();
    expect(services, hasLength(3));
    final def = FitnessBikeDefinition(
      connectedDevice: BleDevice(deviceId: 'dircon://T', name: 'T'),
      connectedDeviceServices: services,
      data: ValueNotifier(''),
      transport: upstream,
    );
    final emulator = DirconEmulator(preferredPort: 0)..deviceName = () => 'KICKR';
    final upstreamSub = upstream.notifications.listen(
      (n) => emulator.processCharacteristic(n.characteristic, n.value, from: def),
    );
    addTearDown(upstreamSub.cancel);
    await emulator.attachDefinition(def);
    await emulator.startServer(mode: RetrofitMode.wifi, mdnsTxt: {'serial-number': Uint8List.fromList('42'.codeUnits)});
    addTearDown(def.dispose);
    addTearDown(emulator.stop);

    final ad = advertiser.active.single;
    expect((ad.name, ad.type, ad.port), ('KICKR - BikeControl', '_wahoo-fitness-tnp._tcp', emulator.boundPort));
    expect(String.fromCharCodes(ad.txt['ble-service-uuids']!), '0x1826,0x1818');
    expect(ad.txt.keys, contains('serial-number'));
    expect(SelfAdvertisementRegistry.instance.containsName(ad.name), isTrue);
    expect(def.isSubscribedToTrainer, isTrue);

    // The app.
    final app = DirconTrainerTransport(id: 'app', host: '127.0.0.1', port: emulator.boundPort!);
    await app.connect();
    final received = <(String, String)>[];
    final sub = app.notifications.listen((n) => received.add((n.characteristic, hex(n.value))));
    addTearDown(sub.cancel);
    final seen = await app.discoverServices();
    expect(seen.map((s) => s.uuid), def.serviceUUIDs);
    expect(emulator.isConnected.value, isTrue);
    const ftms = FitnessBikeDefinition.FITNESS_MACHINE_SERVICE_UUID;
    expect(await app.read(ftms, FitnessBikeDefinition.FITNESS_MACHINE_FEATURE_UUID), hasLength(8));
    await app.subscribe(ftms, controlPoint, indicate: true);
    await app.subscribe(ftms, FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID, indicate: false);

    await until(() => gatt.fake.zwiftWrites.length >= 7, 'the Zwift init');
    await app.write(ftms, controlPoint, unhex('11 00 00 AD 00 28 33'));
    await until(() => gatt.fake.zwiftWrites.contains('04 22 03 10 DA 02'), 'the grade at the trainer');
    expect(received, contains((controlPoint, '80 11 01')));

    def.shiftUp();
    await until(() => gatt.fake.zwiftWrites.contains('04 2A 04 10 F4 CB 01'), 'the gear at the trainer');

    gatt.sendCharacteristicNotification(
      FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID,
      unhex('44 00 A4 0B A0 00 BE 00'),
    );
    await until(
      () => received.contains((FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID, '44 00 A4 0B A0 00 BE 00')),
      'the ride data at the app',
    );

    // A second connection replaces a stale first one.
    final again = DirconTrainerTransport(id: 'app2', host: '127.0.0.1', port: emulator.boundPort!);
    var dropped = false;
    app.onDisconnected = () => dropped = true;
    await again.connect();
    await again.discoverServices();
    await until(() => dropped, 'the first connection to be replaced');
    expect(emulator.isConnected.value, isTrue);

    await emulator.detachDefinition(def);
    expect((emulator.isStarted.value, emulator.boundPort), (false, null));
    expect(advertiser.active, isEmpty);
    expect(SelfAdvertisementRegistry.instance.containsName(ad.name), isFalse);
  });

  test('proxy mode passes reads, writes and notifications through', () async {
    final trainer = FakeTrainer();
    final def = ProxyBikeDefinition(
      services: trainer.services,
      device: BleDevice(deviceId: 'p', name: 'P'),
      data: ValueNotifier(''),
      transport: trainer,
    );
    final emulator = DirconEmulator(preferredPort: 0);
    await emulator.attachDefinition(def);
    await emulator.startServer(mode: RetrofitMode.proxy);
    addTearDown(emulator.stop);
    final app = DirconTrainerTransport(id: 'app', host: '127.0.0.1', port: emulator.boundPort!);
    await app.connect();
    addTearDown(app.disconnect);
    final values = <String>[];
    final sub = app.notifications.listen((n) => values.add(hex(n.value)));
    addTearDown(sub.cancel);
    expect(await app.discoverServices(), hasLength(3));
    const ibd = FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID;
    await app.subscribe('', ibd, indicate: false);
    await app.write('', syncRx, unhex('41 08 05'));
    await until(() => trainer.zwiftWrites.contains('41 08 05'), 'the write');
    expect(trainer.subscribed, ['$ibd notify']);
    expect(emulator.processCharacteristic(ibd, unhex('44 00 A4 0B A0 00 BE 00')), isTrue);
    await until(() => values.isNotEmpty, 'the notification');
    expect((def.powerW.value, def.cadenceRpm.value), (190, 80));
  });

  test('nothing to serve means nothing started', () async {
    final emulator = DirconEmulator(preferredPort: 0);
    await emulator.startServer(mode: RetrofitMode.wifi);
    expect(emulator.isStarted.value, isFalse);
    expect(advertiser.active, isEmpty);
  });

  test('a taken port moves the server to the next one', () async {
    final taken = await ServerSocket.bind(InternetAddress.anyIPv6, 0);
    addTearDown(taken.close);
    final server = ResilientTcpServer(
      preferredPort: taken.port,
      onClientConnected: (_) {},
      onData: (_, _) {},
      onClientDisconnected: () {},
    );
    await server.start();
    addTearDown(server.stop);
    expect(server.boundPort, isNot(taken.port));
  });
}
