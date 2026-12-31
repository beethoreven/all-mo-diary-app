import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Runs [work] (shrinking and storing [total] pictures) under a dialog that shows how many are done. It
/// can't be dismissed: typing meanwhile would move the place the pictures are meant for. A single picture
/// is quick and gets no dialog. null when the screen went away before the end.
Future<T?> runWithPictureProgress<T extends Object>(
  BuildContext context, {
  required int total,
  required Future<T> Function(void Function(int done) onDone) work,
}) async {
  if (total < 2) return work((_) {});
  // Not disposed: the work can outlive the screen, and still counts then.
  final done = ValueNotifier(0);
  final navigator = Navigator.of(context, rootNavigator: true);
  final dialog = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: const Text('正在加入圖片'),
        content: ValueListenableBuilder(
          valueListenable: done,
          builder: (_, n, _) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            LinearProgressIndicator(value: n / total),
            const SizedBox(height: 8),
            Text('$n／$total', textAlign: TextAlign.center),
          ]),
        ),
      ),
    ),
  );
  unawaited(navigator.push(dialog));
  try {
    final result = await work((n) => done.value = n);
    return dialog.isActive ? result : null;
  } finally {
    if (dialog.isActive) navigator.removeRoute(dialog);
  }
}
