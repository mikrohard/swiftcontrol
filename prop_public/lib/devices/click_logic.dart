// Keeps a Zwift Click V2 usable without Zwift, the way TrainerHUD does it
// (Copyright (c) 2026 Hugo Bourret-Desmarais, MIT; see THIRD_PARTY_NOTICES.md):
// a left puck that Zwift has not unlocked goes silent about a minute after
// connecting, so it is restarted shortly before; the right puck is never locked
// and only gets a sign of life.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:prop/protocol/zwift_trainer_messages.dart';
import 'package:prop/utils/constants.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// Where the right puck's keep-awake has got to, for the app to show.
enum ClickKeepAwakeStatus {
  /// No right puck connected, so there is nothing to keep awake.
  idle,

  /// Working, but with no left puck in range.
  waitingForLeftSide,

  /// Running.
  active,

  /// The last attempt failed; the loop keeps retrying.
  failed,
}

class ClickLogic {
  static final _resettingDevices = <String>{};

  /// Whether a left puck is currently in range. Supplied by the app.
  static bool Function()? isLeftSideNearby;

  /// Where the right puck's keep-awake has got to.
  static final keepAwakeStatus = ValueNotifier<ClickKeepAwakeStatus>(ClickKeepAwakeStatus.idle);

  /// Nudges a pending keep-awake to start now.
  static void startKeepAwakeIfPending() {}

  /// Forgets the right puck and clears the status.
  static void forgetKeepAwake([String? deviceId]) {
    if (deviceId == null) {
      for (final timer in _keepAlive.values) {
        timer.cancel();
      }
      _keepAlive.clear();
    } else {
      _keepAlive.remove(deviceId)?.cancel();
    }
    if (_keepAlive.isEmpty) keepAwakeStatus.value = ClickKeepAwakeStatus.idle;
  }

  static const _restartAfter = Duration(seconds: 50);
  static const _keepAliveInterval = Duration(seconds: 20);
  static final _reset = Uint8List.fromList(const [0x18]);

  static final _restarts = <String, Timer>{};
  static final _keepAlive = <String, Timer>{};

  static bool isResetting(String deviceId) => _resettingDevices.contains(deviceId);

  static void clearResetting(String deviceId) => _resettingDevices.remove(deviceId);

  /// Invoked right before a RESET command is sent.
  static void Function(String deviceId)? onResetSent;

  static void processData(Uint8List bytes, {required String deviceId, required List<BleService> services}) {}

  /// Called once the puck has been started with RideOn.
  static Future<void> setupHandshake(List<BleService> services, String deviceId, {required bool isRight}) async {
    final service = services
        .where(
          (s) => s.characteristics.any(
            (c) => c.uuid.toLowerCase() == FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID_LC,
          ),
        )
        .firstOrNull;
    if (service == null) return;

    Future<bool> write(Uint8List command) async {
      try {
        await UniversalBle.write(
          deviceId,
          service.uuid,
          FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID_LC,
          command,
          withoutResponse: true,
        );
        return true;
      } catch (e) {
        Logger.warn('Click V2: write failed: $e');
        return false;
      }
    }

    if (isRight) {
      _keepAlive.remove(deviceId)?.cancel();
      keepAwakeStatus.value = ClickKeepAwakeStatus.active;
      _keepAlive[deviceId] = Timer.periodic(_keepAliveInterval, (_) async {
        final ok = await write(ZwiftTrainerMessages.getDeviceInfo);
        if (!_keepAlive.containsKey(deviceId)) return;
        keepAwakeStatus.value = ok ? ClickKeepAwakeStatus.active : ClickKeepAwakeStatus.failed;
      });
      return;
    }

    _restarts.remove(deviceId)?.cancel();
    _restarts[deviceId] = Timer(_restartAfter, () async {
      _restarts.remove(deviceId);
      _resettingDevices.add(deviceId);
      onResetSent?.call(deviceId);
      if (!await write(_reset)) _resettingDevices.remove(deviceId);
    });
  }

  /// Calls off the pending restarts, e.g. when the rider picks another way to
  /// unlock the left puck.
  static void resetTimer() {
    for (final timer in _restarts.values) {
      timer.cancel();
    }
    _restarts.clear();
  }
}
