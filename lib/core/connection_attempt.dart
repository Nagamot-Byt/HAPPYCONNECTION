import 'dart:async';

import 'package:medlink_connect/core/exceptions.dart';

/// Budget and cancellation token for a single connection attempt.
///
/// The workflow never waits on a platform operation without a limit: every
/// await goes through [guard], which aborts with
/// [ConnectionCancelledException] when the user cancels and with
/// [ConnectionTimeoutException] when the global budget is exhausted.
class ConnectionAttempt {
  ConnectionAttempt({
    this.budget = const Duration(seconds: 75),
  }) : _deadline = DateTime.now().add(budget);

  /// Maximum wall-clock time the attempt may take.
  final Duration budget;

  final DateTime _deadline;
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  /// Resolves when the user cancels the attempt.
  Future<void> get whenCancelled => _cancelled.future;

  Duration get remaining => _deadline.difference(DateTime.now());

  bool get isExpired => remaining <= Duration.zero;

  void cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  /// Awaits [operation] under the remaining budget and the cancellation token.
  ///
  /// [timeout] narrows the limit for a single step (for example, a route
  /// change should not consume the whole budget). The underlying operation
  /// keeps running after a cancellation; callers must treat the result as
  /// abandoned, which is safe because every step is idempotent or is rolled
  /// back by the workflow.
  Future<T> guard<T>(Future<T> operation, {Duration? timeout}) {
    if (isCancelled) {
      return Future<T>.error(const ConnectionCancelledException());
    }
    final left = remaining;
    if (left <= Duration.zero) {
      return Future<T>.error(const ConnectionTimeoutException());
    }
    final limit = timeout != null && timeout < left ? timeout : left;
    final limited = operation.timeout(
      limit,
      onTimeout: () => throw const ConnectionTimeoutException(),
    );
    if (_cancelled.isCompleted) {
      return Future<T>.error(const ConnectionCancelledException());
    }
    return Future.any<T>([
      limited,
      _cancelled.future.then<T>(
        (_) => throw const ConnectionCancelledException(),
      ),
    ]);
  }

  /// Runs [duration] respecting cancellation and the global budget.
  Future<void> delay(Duration duration) =>
      guard(Future<void>.delayed(duration), timeout: duration * 2);
}
