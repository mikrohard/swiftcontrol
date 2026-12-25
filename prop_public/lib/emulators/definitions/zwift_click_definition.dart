// Inert in the open build: Zwift's unlock of a Click is not relayed over the
// bridge, so the definition offers no service.

import 'package:flutter/foundation.dart';
import 'package:prop/emulators/definitions/proxy_bike_definition.dart';

class ZwiftClickDefinition extends ProxyBikeDefinition {
  final DateTime connectionDate;
  Uint8List? vendorMessage;
  final ValueNotifier<bool> isUnlocked;
  final ValueNotifier<bool> alreadyUnlocked;
  final ValueNotifier<bool> waiting;
  final ValueNotifier<bool> isStarted;

  /// Prefix of the prefs keys this controller's unlock state is stored under.
  final String unlockKeyPrefix;

  bool Function()? onChallengeSpent;

  ZwiftClickDefinition({
    required super.services,
    required this.isUnlocked,
    required this.alreadyUnlocked,
    required this.waiting,
    required this.isStarted,
    required this.connectionDate,
    required this.vendorMessage,
    required super.device,
    required super.data,
    this.unlockKeyPrefix = 'clickV2',
  });

  @override
  List<String> get serviceUUIDs => const [];

  @override
  List<String> get advertiseServiceUUIDs => const [];

  @override
  void onWriteRequest(String characteristicUUID, List<int> characteristicData) {}
}
