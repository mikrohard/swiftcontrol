// Test vectors from TrainerHUD's SelfTest.swift (MIT, see THIRD_PARTY_NOTICES.md).
import 'package:flutter_test/flutter_test.dart';
import 'package:prop/dircon/dircon_framing.dart';
import 'package:prop/protocol/zwift_trainer_messages.dart';
import 'package:prop/utils/cps_measurement.dart';
import 'package:prop/utils/csc_measurement.dart';
import 'package:prop/utils/indoor_bike_data.dart';

import 'fake_trainer.dart';

void main() {
  test('gear commands', () {
    expect(hex(ZwiftTrainerMessages.gear(2.40)), '04 2A 04 10 C0 BB 01');
    expect(hex(ZwiftTrainerMessages.gear(2.40, bikeKg: 8.31, riderKg: 85)), '04 2A 0A 10 C0 BB 01 20 BF 06 28 B4 42');
    expect(hex(ZwiftTrainerMessages.gear(0)), '04 2A 02 10 00');
  });

  test('simulation commands', () {
    expect(hex(ZwiftTrainerMessages.simulation(173, full: true)), '04 22 0B 08 00 10 DA 02 18 EC 27 20 90 03');
    expect(hex(ZwiftTrainerMessages.simulation(-85, full: false)), '04 22 03 10 A9 01');
    expect(hex(ZwiftTrainerMessages.simulation(0, full: false)), '04 22 02 10 00');
  });

  test('handshake and requests', () {
    expect(hex(ZwiftTrainerMessages.rideOn), '52 69 64 65 4F 6E 02 01');
    expect(hex(ZwiftTrainerMessages.getGearRatio), '00 08 88 04');
    expect(ZwiftTrainerMessages.isRideOnResponse(unhex('52 69 64 65 4F 6E 02 00')), isTrue);
    expect(ZwiftTrainerMessages.isRideOnResponse(unhex('3C 08 00')), isFalse);
  });

  test('trainer data', () {
    final data = ZwiftTrainerMessages.parseNotification(
      unhex('03 08 BE 01 10 50 18 BD 06 20 00 28 E2 BA 01 30 8B EB 01'),
    )!;
    expect((data.power, data.cadence, data.bikeSpeed), (190, 80, 829));
    expect(ZwiftTrainerMessages.parseNotification(unhex('2A 08 01')), isNull);
  });

  test('indoor bike data', () {
    final data = IndoorBikeData.parse(unhex('44 00 A4 0B A0 00 BE 00'))!;
    expect((data.speedKph, data.cadenceRpm, data.powerW, data.heartRateBpm), (29.8, 80, 190, null));
    expect(hex(data.encode()), '44 00 A4 0B A0 00 BE 00');
    const withHeartRate = IndoorBikeData(speedKph: 30, cadenceRpm: 90, powerW: 250, heartRateBpm: 140);
    expect(IndoorBikeData.parse(withHeartRate.encode())!.heartRateBpm, 140);
    expect(IndoorBikeData.parse([0x44]), isNull);
  });

  test('cycling power', () {
    final data = CpsMeasurement.parse(unhex('20 00 C8 00 34 12 00 40'))!;
    expect((data.powerWatts, data.cumCrankRevs, data.lastCrankEventTime1024s), (200, 0x1234, 0x4000));
    expect(hex(buildCyclingPowerMeasurement(200, crankRevs: 0x1234, eventTime1024: 0x4000)), '20 00 C8 00 34 12 00 40');
    expect(CpsMeasurement.parse(unhex('20 00 C8 00 34')), isNull);
  });

  test('cadence from crank revolutions, across the counter wrap', () {
    expect(crankCadenceRpm(10, 0, 11, 768), 80);
    expect(crankCadenceRpm(0xFFFF, 0xFF00, 0, 0x0200), 80);
    expect(crankCadenceRpm(10, 0, 10, 0), isNull);
    final next = advanceCrankCounter(crankRevs: 10, eventTime1024: 0, rpm: 80);
    expect(next, (crankRevs: 11, eventTime1024: 768));
  });

  test('DirCon frames survive any chunking', () {
    final bytes = [
      ...DirconMessage(msgId: 1, seqNum: 7, respCode: 0).encode(),
      ...DirconMessage(msgId: 6, seqNum: 0, respCode: 0, body: List.filled(300, 9)).encode(),
    ];
    final frames = DirconFrameAccumulator();
    final messages = [for (final b in bytes) ...frames.addBytes([b])];
    expect(messages.map((m) => (m.msgId, m.seqNum, m.body.length)), [(1, 7, 0), (6, 0, 300)]);
    expect(DirconCodec.uuidFromBytes(DirconCodec.uuidToBytes('1826')), '00001826-0000-1000-8000-00805f9b34fb');
  });
}
