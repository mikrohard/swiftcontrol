import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/definitions/fitness_bike_definition.dart';
import 'package:prop/emulators/transporter/transporter.dart';

import 'fake_trainer.dart';

class _App extends Transporter {
  _App(BleDefinition definition) : super(definition: definition);
  final received = <(String, String)>[];
  @override
  void sendCharacteristicNotification(String characteristicUUID, List<int> data, {int responseCode = 1}) =>
      received.add((characteristicUUID, hex(data)));
  Iterable<String> on(String uuid) => received.where((r) => r.$1 == uuid).map((r) => r.$2);
}

void main() {
  /// Runs [body] against a started trainer whose handshake has settled.
  void ride(FakeTrainer trainer, void Function(FakeAsync async, FitnessBikeDefinition def) body, {int settle = 3}) {
    fakeAsync((async) {
      final def = trainer.definition..subscribeToTrainer();
      async.elapse(Duration(seconds: settle));
      body(async, def);
      def.dispose();
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty, reason: 'dispose stops everything');
    });
  }

  void sendsApp(FitnessBikeDefinition def, String bytes) => def.onWriteRequest(controlPoint, unhex(bytes));

  group('a trainer with the Zwift protocol', () {
    test('is greeted and set up like Zwift does', () {
      final trainer = FakeTrainer();
      trainer.definition
        ..setBicycleWeightKg(8.31)
        ..setRiderWeightKg(85);
      ride(trainer, (async, def) {
        expect(trainer.subscribed, containsAll(['$zwiftAsync notify', '$syncTx indicate', '$controlPoint indicate']));
        expect(trainer.zwiftWrites, [
          '52 69 64 65 4F 6E 02 01',
          '41 08 05',
          '04 2A 0A 10 C0 BB 01 20 BF 06 28 B4 42',
          '00 08 00',
          '04 22 0A 08 00 10 00 18 EC 27 20 90 03',
          '04 2A 04 10 C0 BB 01',
          '00 08 88 04',
        ]);
        expect(trainer.ftmsWrites, isEmpty);
        expect(def.controlProtocol, TrainerControlProtocol.zwiftHub);
        expect(def.zwiftHandshakeSummary, 'ok');
      });
    });

    test('gets each shift as a gear ratio', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        trainer.zwiftWrites.clear();
        expect(def.shiftUp(), isTrue);
        async.elapse(const Duration(milliseconds: 100));
        // 2.61 = 26100
        expect(trainer.zwiftWrites, ['04 2A 04 10 F4 CB 01', '00 08 88 04']);
        expect((def.currentGear.value, def.gearRatio.value), (13, 2.61));
        expect(def.trainerMode.value, TrainerMode.simModeVirtualShifting);
      });
    });

    test('quick shifts collapse into the last gear', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        trainer.zwiftWrites.clear();
        for (var i = 0; i < 6; i++) {
          def.shiftUp();
        }
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.zwiftWrites.where((w) => w.startsWith('04 2A')).length, lessThanOrEqualTo(2));
        // Gear 18: 3.74
        expect(trainer.zwiftWrites.where((w) => w.startsWith('04 2A')).last, '04 2A 04 10 98 A4 02');
      });
    });

    test('follows the app\'s grade, and keeps the link alive', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        trainer.zwiftWrites.clear();
        sendsApp(def, '11 00 00 AD 00 28 33');
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.zwiftWrites, ['04 22 03 10 DA 02']);
        expect((def.appGrade.value, def.simGrade.value), (173, 173));
        async.elapse(const Duration(seconds: 10));
        expect(trainer.zwiftWrites, List.filled(3, '04 22 03 10 DA 02'));
      });
    });

    test('rides ERG over FTMS and comes back to grade and gear', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        trainer.zwiftWrites.clear();
        sendsApp(def, '05 C8 00');
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.ftmsWrites, ['00', '07', '05 C8 00']);
        expect((def.trainerMode.value, def.ergTargetPower.value, def.isManualErg), (TrainerMode.ergMode, 200, false));
        async.elapse(const Duration(seconds: 10));
        expect(trainer.zwiftWrites, isEmpty, reason: 'no grade while in ERG');

        sendsApp(def, '11 00 00 64 00 28 33');
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.zwiftWrites, [
          '04 22 0B 08 00 10 C8 01 18 EC 27 20 90 03',
          '04 2A 04 10 C0 BB 01',
          '00 08 88 04',
        ]);
      });
    });

    test('is released on dispose', () {
      final trainer = FakeTrainer();
      ride(trainer, (_, _) => trainer.zwiftWrites.clear());
      expect(trainer.zwiftWrites, ['04 2A 02 10 00']);
    });

    test('a failed write is made up for', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        trainer.failWrites = true;
        def.shiftUp();
        async.elapse(const Duration(milliseconds: 100));
        expect(def.lastControlWrite!.ok, isFalse);
        trainer
          ..failWrites = false
          ..zwiftWrites.clear();
        async.elapse(const Duration(seconds: 6));
        expect(trainer.zwiftWrites, contains('04 2A 04 10 F4 CB 01'));
      });
    });

    test('difficulty, front ring and a rider-set chain scale the ratio', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        String lastGear() {
          async.elapse(const Duration(milliseconds: 100));
          return trainer.zwiftWrites.lastWhere((w) => w.startsWith('04 2A'));
        }

        def.setDifficultyPct(50);
        expect(lastGear(), '04 2A 03 10 E0 5D', reason: '1.20');
        def
          ..setDifficultyPct(100)
          ..setFrontShiftEnabled(true)
          ..setChainringTeeth(30, 60)
          ..toggleFrontChainring();
        expect(lastGear(), '04 2A 04 10 80 F7 02', reason: '4.80');
        def
          ..toggleFrontChainring()
          ..setRealChainRatio(1.5, setByRider: true);
        expect(lastGear(), '04 2A 04 10 80 F7 02', reason: '2.40 on a 1.5 chain');
      });
    });
  });

  group('without the Zwift protocol', () {
    test('a trainer that never answers falls back to FTMS', () {
      final trainer = FakeTrainer(answersRideOn: false);
      ride(trainer, settle: 14, (async, def) {
        expect(trainer.zwiftWrites, List.filled(3, '52 69 64 65 4F 6E 02 01'));
        expect(def.controlProtocol, TrainerControlProtocol.ftms);
        sendsApp(def, '11 00 00 F4 01 28 33');
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.ftmsWrites, ['00', '07', '11 00 00 F4 01 28 33'], reason: '5 % in the neutral gear, as it came');
      });
    });

    test('a gear is felt as about half a percent of grade', () {
      final trainer = FakeTrainer(zwift: false);
      ride(trainer, (async, def) {
        expect(trainer.ftmsWrites, isEmpty, reason: 'the trainer is left alone until asked');
        def.shiftUp();
        async.elapse(const Duration(milliseconds: 100));
        final up = unhex(trainer.ftmsWrites.last);
        expect(up.first, 0x11);
        expect(up[3] | up[4] << 8, closeTo(50, 5));
        def.setTargetGear(1);
        async.elapse(const Duration(milliseconds: 100));
        final down = unhex(trainer.ftmsWrites.last);
        expect((down[3] | down[4] << 8) - 0x10000, closeTo(-670, 20));
      });
    });

    test('control is asked for again when the trainer took it back', () {
      final trainer = FakeTrainer(zwift: false);
      ride(trainer, (async, def) {
        def.shiftUp();
        async.elapse(const Duration(milliseconds: 100));
        trainer.ftmsWrites.clear();
        def.onNotification(FitnessBikeDefinition.FITNESS_MACHINE_STATUS_UUID, unhex('FF'));
        def.shiftUp();
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.ftmsWrites.take(2), ['00', '07']);
      });
    });

    test('a refused command is reported', () {
      final trainer = FakeTrainer(zwift: false)..ftmsResults[0x11] = 4;
      ride(trainer, (async, def) {
        def.shiftUp();
        async.elapse(const Duration(milliseconds: 100));
        expect(def.lastControlWrite!.ok, isFalse);
      });
    });
  });

  test('forcing FTMS and going back switches the running trainer over', () {
    final trainer = FakeTrainer();
    ride(trainer, (async, def) {
      trainer.zwiftWrites.clear();
      def.setControlProtocolOverride(TrainerControlProtocol.ftms);
      def.shiftUp();
      async.elapse(const Duration(seconds: 1));
      expect(trainer.zwiftWrites, ['04 2A 02 10 00']);
      expect(trainer.ftmsWrites.last, startsWith('11'));
      def.setControlProtocolOverride(null);
      async.elapse(const Duration(seconds: 2));
      expect(trainer.zwiftWrites, contains('04 2A 04 10 F4 CB 01'));
    });
  });

  group('the rider\'s own ERG hold', () {
    test('holds off the app\'s grade and hands it back afterwards', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        def.setManualErgPower(180);
        sendsApp(def, '11 00 00 2C 01 28 33');
        async.elapse(const Duration(milliseconds: 100));
        expect((def.trainerMode.value, def.isManualErg), (TrainerMode.ergMode, true));
        def.exitErgMode();
        async.elapse(const Duration(milliseconds: 100));
        expect(trainer.zwiftWrites, contains('04 22 0B 08 00 10 D8 04 18 EC 27 20 90 03'));
        expect((def.isManualErg, def.ergTargetPower.value, def.lastErgTarget), (false, null, 180));
      });
    });

    test('lets go when the rider stops, but not before they started', () {
      final trainer = FakeTrainer();
      ride(trainer, (async, def) {
        var released = 0;
        def
          ..onPowerLockReleased = (() => released++)
          ..setManualErgPower(180)
          ..simulateTrainerSampleForTesting(cadence: 0, powerW: 0);
        async.elapse(const Duration(seconds: 4));
        expect(def.isManualErg, isTrue);
        def
          ..simulateTrainerSampleForTesting(cadence: 85, powerW: 180)
          ..simulateTrainerSampleForTesting(cadence: 10, powerW: 20);
        async.elapse(const Duration(seconds: 4));
        expect((def.isManualErg, released), (false, 1));
      });
    });

    test('an ERG target from the app takes over', () {
      ride(FakeTrainer(), (async, def) {
        def.setManualErgPower(180);
        sendsApp(def, '05 DC 00');
        expect((def.ergTargetPower.value, def.isManualErg), (220, false));
      });
    });
  });

  group('towards the app', () {
    test('every command is answered', () {
      final def = FakeTrainer().definition;
      final app = _App(def);
      for (final c in ['00', '07', '11 00 00 F4 01 28 33', '05 C8 00', '04 10', '05', '08 01']) {
        sendsApp(def, c);
      }
      expect(app.on(controlPoint), [
        '80 00 01', '80 07 01', '80 11 01', '80 05 01', '80 04 02', '80 05 03', '80 08 01', //
      ]);
    });

    test('the trainer\'s data arrives as FTMS and Cycling Power', () {
      ride(FakeTrainer(), (async, def) {
        final app = _App(def);
        def.onNotification(FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID, unhex('44 00 A4 0B A0 00 BE 00'));
        expect((def.powerW.value, def.cadenceRpm.value, def.speedKph.value), (190, 80, 29.8));
        expect(app.on(FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID).last, '44 00 A4 0B A0 00 BE 00');
        expect(app.on(FitnessBikeDefinition.CYCLING_POWER_MEASUREMENT_UUID).last, startsWith('20 00 BE 00'));
      });
    });

    test('falls back to the Zwift data, and to zero once the trainer is silent', () {
      ride(FakeTrainer(), (async, def) {
        final zwiftData = unhex('03 08 BE 01 10 50 18 BD 06 20 00 28 E2 BA 01 30 8B EB 01');
        def.onNotification(FitnessBikeDefinition.INDOOR_BIKE_DATA_UUID, unhex('44 00 A4 0B A0 00 C8 00'));
        def.onNotification(zwiftAsync, zwiftData);
        expect(def.powerW.value, 200, reason: 'FTMS is preferred');
        async.elapse(const Duration(seconds: 3));
        def.onNotification(zwiftAsync, zwiftData);
        expect(def.powerW.value, 190);
        async.elapse(const Duration(seconds: 7));
        expect((def.powerW.value, def.cadenceRpm.value, def.speedKph.value), (0, 0, 0));
      });
    });

    test('an external sensor wins until it is gone', () {
      final def = FakeTrainer().definition..simulateTrainerSampleForTesting(cadence: 80, powerW: 190);
      def.setExternalPower(205);
      expect((def.powerW.value, def.trainerOwnPowerW), (205, 190));
      def.setExternalPower(null);
      expect(def.powerW.value, 190);
    });
  });

  test('gear sets', () {
    final def = FakeTrainer().definition;
    expect((def.maxGear, def.currentGear.value, def.neutralGear), (24, 12, 12));
    expect(FitnessBikeDefinition.defaultGearRatiosFor(12), hasLength(12));
    expect(FitnessBikeDefinition.defaultGearRatiosFor(12).last, 5.49);
    def.setMaxGear(12);
    expect((def.maxGear, def.currentGear.value), (12, def.neutralGear));
    expect(def.setTargetGear(99), isTrue);
    expect(def.setTargetGear(99), isFalse);
    expect(def.currentGear.value, 12);
    def.setGearRatios([1, 2, 3]);
    expect(def.currentGear.value, 3);
  });
}
