// Not part of the open build: BikeControl does not pose as a Zwift controller.
// Starting it fails instead of pretending to run.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Uint8List;

class ClickEmulator {
  final ValueNotifier<bool> isStarted = ValueNotifier(false);
  final ValueNotifier<bool> isConnected = ValueNotifier(false);

  /// Called with the controller's answer to a relayed unlock challenge.
  void Function(Uint8List authResponse)? onAuthResponse;

  /// Relays an unlock challenge to the connected app. No-op in the stub.
  void sendChallenge(List<int> challenge) {}

  void clearChallenge() {}

  Future<void> startServer(bool hello, {String? name}) async {
    throw UnsupportedError('Emulating a Zwift controller is not available in the open source build');
  }

  Future<void> stop() async {
    isStarted.value = false;
    isConnected.value = false;
  }

  void writeNotification(List<int> bytes) {}
}
