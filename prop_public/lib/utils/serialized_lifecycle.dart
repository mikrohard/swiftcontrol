import 'dart:async';

/// Runs operations one at a time, in call order, so two un-awaited start/stop
/// calls can never interleave. A failed operation does not block the next.
class SerializedLifecycle {
  /// The last operation queued; null while nothing runs.
  Future<void>? _tail;

  Future<T> run<T>(Future<T> Function() op) {
    final result = (_tail ?? Future<void>.value()).then((_) => op());
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {}).whenComplete(() {
      if (identical(_tail, tail)) _tail = null;
    });
    _tail = tail;
    return result;
  }
}
