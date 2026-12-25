import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prop/devices/click_logic.dart';
import 'package:prop/utils/constants.dart';
import 'package:universal_ble/universal_ble.dart';

import 'fake_trainer.dart';

class _Platform extends UniversalBlePlatform {
  final writes = <String>[];
  @override
  Future<void> writeValue(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  ) async => writes.add('$deviceId ${hex(value)}');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Platform ble;
  final services = [
    BleService(FtmsMdnsConstants.ZWIFT_PLAY_SERVICE_UUID, [
      BleCharacteristic(syncRx, [CharacteristicProperty.writeWithoutResponse], []),
    ]),
  ];
  setUp(() => UniversalBle.setInstance(ble = _Platform()));
  tearDown(() {
    ClickLogic.resetTimer();
    ClickLogic.forgetKeepAwake();
    ClickLogic.onResetSent = null;
  });

  test('the left puck is restarted once, just before it would go silent', () {
    fakeAsync((async) {
      final sent = <String>[];
      ClickLogic.onResetSent = sent.add;
      ClickLogic.setupHandshake(services, 'L', isRight: false);
      async.elapse(const Duration(seconds: 49));
      expect(ble.writes, isEmpty);
      async.elapse(const Duration(seconds: 120));
      expect((ble.writes.single, sent.single), ('L 18', 'L'));
      expect(ClickLogic.isResetting('L'), isTrue);
      ClickLogic.clearResetting('L');
    });
  });

  test('a restart can be called off', () {
    fakeAsync((async) {
      ClickLogic.setupHandshake(services, 'L', isRight: false);
      ClickLogic.resetTimer();
      async.elapse(const Duration(minutes: 2));
      expect(ble.writes, isEmpty);
    });
  });

  test('the right puck is kept awake, never restarted', () {
    fakeAsync((async) {
      ClickLogic.setupHandshake(services, 'R', isRight: true);
      async.elapse(const Duration(seconds: 61));
      expect(ble.writes, List.filled(3, 'R 00 08 00'));
      expect(ClickLogic.keepAwakeStatus.value, ClickKeepAwakeStatus.active);
      ClickLogic.forgetKeepAwake('R');
      async.elapse(const Duration(minutes: 1));
      expect(ble.writes, hasLength(3));
      expect(ClickLogic.keepAwakeStatus.value, ClickKeepAwakeStatus.idle);
    });
  });
}
