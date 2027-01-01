import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme.dart';

/// Shows a short message: [toaster]'s function.
typedef Toaster = void Function(String message, {Duration duration});

/// A short message near the bottom of the screen, above everything else. Every message of the app goes
/// through here.
void toast(BuildContext context, String message, {Duration duration = const Duration(seconds: 3)}) =>
    toaster(context)(message, duration: duration);

/// [toast] for work that may end after its page is gone: taken while [context] can still be used, it shows
/// the message on whatever is on the screen by then.
Toaster toaster(BuildContext context) {
  final host = context.findAncestorStateOfType<ToastHostState>();
  assert(host != null, 'no ToastHost: the message would show nowhere');
  return (message, {duration = const Duration(seconds: 3)}) => host?.show(message, duration);
}

/// The layer the messages are drawn in, around the whole Navigator (MaterialApp.builder).
///
/// ★ Not a SnackBar: that belongs to a page's Scaffold, so a dialog or bottom sheet covers it, and something
///   that failed looks like nothing happened. Nothing the Navigator opens can cover this layer.
class ToastHost extends StatefulWidget {
  const ToastHost({super.key, required this.child});

  final Widget child;

  @override
  State<ToastHost> createState() => ToastHostState();
}

class ToastHostState extends State<ToastHost> {
  String? _message;
  Timer? _timer;

  /// A new message replaces the one showing.
  void show(String message, Duration duration) {
    if (!mounted) return;
    _timer?.cancel();
    _timer = Timer(duration, _hide);
    setState(() => _message = message);
  }

  void _hide() {
    _timer?.cancel();
    if (mounted) setState(() => _message = null);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// How far above the bottom of the screen: clear of the tabs and of the buttons of a page or dialog, which
  /// can still be pressed.
  static const _aboveButtons = 108.0;

  @override
  Widget build(BuildContext context) {
    final message = _message;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final safe = MediaQuery.viewPaddingOf(context);
    return Stack(children: [
      Positioned.fill(child: widget.child),
      if (message != null)
        Positioned(
          left: 16,
          right: 16,
          top: safe.top + 16,
          bottom: keyboard > 0 ? keyboard + 16 : safe.bottom + _aboveButtons,
          child: Align(alignment: Alignment.bottomCenter, child: _card(context, message)),
        ),
    ]);
  }

  /// Goes when tapped, too.
  Widget _card(BuildContext context, String message) {
    final c = context.colors;
    return Semantics(
      liveRegion: true,
      container: true,
      child: GestureDetector(
        onTap: _hide,
        child: Material(
          color: c.surface2,
          elevation: 8,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: c.accent)),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Text(message, style: Theme.of(context).textTheme.bodyMedium!.copyWith(color: c.text)),
          ),
        ),
      ),
    );
  }
}
