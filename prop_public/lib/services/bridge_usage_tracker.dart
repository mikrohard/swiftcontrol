import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The open build has no daily virtual shifting budget: nothing is counted and
/// it never runs out.
class BridgeUsageTracker {
  final SharedPreferences prefs;
  final Duration dailyLimit;

  BridgeUsageTracker({required this.prefs, required this.dailyLimit});

  ValueListenable<Duration> get usedTodayListenable => _usedToday;
  final ValueNotifier<Duration> _usedToday = ValueNotifier(Duration.zero);

  /// Time used by bridge sessions today.
  Duration get usedToday => Duration.zero;

  /// How much of today's budget is left.
  Duration get remainingToday => dailyLimit;

  bool get isExhausted => false;

  bool get isCountingDown => false;

  Stream<void> get onBudgetExhausted => const Stream.empty();

  void startSession({required bool Function() isActive}) {}

  void stopSession() {}
}
