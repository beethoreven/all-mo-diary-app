import 'dart:async';

/// Runs [run] over [items], at most [atOnce] at a time. After a failure nothing new starts; the ones in
/// flight finish, then the first failure is thrown, as it would be one at a time.
Future<void> together<T>(List<T> items, int atOnce, Future<void> Function(T item) run) async {
  var next = 0;
  (Object, StackTrace)? failure;
  Future<void> worker() async {
    while (failure == null && next < items.length) {
      final item = items[next++];
      try {
        await run(item);
      } catch (e, st) {
        failure ??= (e, st);
      }
    }
  }

  await Future.wait([for (var i = 0; i < atOnce && i < items.length; i++) worker()]);
  final failed = failure;
  if (failed != null) Error.throwWithStackTrace(failed.$1, failed.$2);
}

/// Lets one piece of work at a time through, in the order they came: for what can't be shared, such as a
/// file that several downloads are packed into.
class OneAtATime {
  Future<void> _last = Future.value();

  Future<void> call(Future<void> Function() work) {
    final mine = _last.then((_) => work());
    // One that fails tells whoever waits for it, and keeps nobody else from their turn.
    _last = mine.then((_) {}, onError: (Object _) {});
    return mine;
  }
}
