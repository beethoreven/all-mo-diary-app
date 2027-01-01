import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../widgets/common.dart';

/// 「存到手機相簿」, on the pages where one picture or video fills the screen.
class SaveToAlbumButton extends StatefulWidget {
  const SaveToAlbumButton({super.key, required this.save, this.style});

  /// Saves, and returns what to tell the user. null while there is nothing to save yet.
  final Future<String> Function()? save;
  final ButtonStyle? style;

  @override
  State<SaveToAlbumButton> createState() => _SaveToAlbumButtonState();
}

class _SaveToAlbumButtonState extends State<SaveToAlbumButton> {
  /// Under way: a second tap would save it twice.
  bool _busy = false;

  Future<void> _save(Future<String> Function() save) async {
    final show = toaster(context); // Told even when the page was left meanwhile.
    setState(() => _busy = true);
    final said = await save();
    show(said);
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final save = widget.save;
    return IconButton(
      tooltip: '存到手機相簿',
      onPressed: _busy || save == null ? null : () => unawaited(_save(save)),
      style: widget.style ?? IconButton.styleFrom(foregroundColor: Colors.white, disabledForegroundColor: Colors.white38),
      icon: const Icon(Icons.save_alt_rounded),
    );
  }
}
