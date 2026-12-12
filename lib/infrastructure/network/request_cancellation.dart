import 'dart:async';

class RequestCancelled implements Exception {
  const RequestCancelled();
}

/// One operation can own several requests, including retry timers.
class RequestCancellation {
  final _listeners = <void Function()>{};
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void throwIfCancelled() {
    if (_cancelled) throw const RequestCancelled();
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  Future<T> bind<T>(Future<T> work, {void Function()? onCancel}) {
    final interrupted = Completer<T>();
    void interrupt() {
      interrupted.completeError(const RequestCancelled());
      onCancel?.call();
    }

    if (_cancelled) {
      interrupt();
    } else {
      _listeners.add(interrupt);
    }
    return Future.any([work, interrupted.future])
        .whenComplete(() => _listeners.remove(interrupt));
  }

  Future<void> delay(Duration duration) {
    throwIfCancelled();
    final done = Completer<void>();
    final timer = Timer(duration, done.complete);
    return bind(done.future, onCancel: timer.cancel);
  }
}
