// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../domain/mood.dart';
import '../theme.dart';

/// The dot colour of a mood; no mood is the diary dot (blue). The dark theme uses lighter shades
/// so every dot stands out from its dark background. 平靜 is white, so in the light theme its dot
/// gets an outline (see [MoodDot]).
Color moodColor(BuildContext context, Mood? mood) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return switch (mood) {
    null => context.colors.diaryDot,
    Mood.calm => dark ? const Color(0xFFF2F2F2) : const Color(0xFFFFFFFF),
    Mood.happy => dark ? const Color(0xFFF6D365) : const Color(0xFFF2BE22),
    Mood.angry => dark ? const Color(0xFFFF93B0) : const Color(0xFFF0789A),
    Mood.gloomy => dark ? const Color(0xFFA8A8A8) : const Color(0xFF9A9A9A),
    Mood.upset => dark ? const Color(0xFF8FE0B8) : const Color(0xFF6CCB9C),
    Mood.nervous => dark ? const Color(0xFFB892EC) : const Color(0xFF8A56C8),
  };
}

String moodLabel(Mood? mood) => mood?.label ?? Mood.noneLabel;

class MoodDot extends StatelessWidget {
  const MoodDot({super.key, required this.mood, this.size = 10});

  final Mood? mood;
  final double size;

  @override
  Widget build(BuildContext context) {
    final outlined = mood == Mood.calm && Theme.of(context).brightness == Brightness.light;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: moodColor(context, mood),
        shape: BoxShape.circle,
        border: outlined ? Border.all(color: const Color(0xFFB8AF9C), width: 1) : null,
      ),
    );
  }
}

/// A dot and the mood's word side by side.
class MoodTag extends StatelessWidget {
  const MoodTag({super.key, required this.mood, this.label, this.style, this.dotSize = 10, this.gap = 6});

  final Mood? mood;

  /// Shown instead of the mood's word.
  final String? label;
  final TextStyle? style;
  final double dotSize;
  final double gap;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MoodDot(mood: mood, size: dotSize),
          SizedBox(width: gap),
          Text(label ?? moodLabel(mood), style: style ?? Theme.of(context).textTheme.labelMedium),
        ],
      );
}

/// The small box at the end of the title while writing: shows the chosen mood (「無」 by default)
/// and opens a drop-down list of moods.
class MoodPicker extends StatelessWidget {
  const MoodPicker({super.key, required this.mood, required this.onChanged});

  final Mood? mood;
  final ValueChanged<Mood?> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // A wrapper, because a menu item whose value is null counts as "closed without choosing".
    return PopupMenuButton<({Mood? mood})>(
      tooltip: '心情',
      initialValue: (mood: mood),
      position: PopupMenuPosition.under,
      color: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      onSelected: (picked) => onChanged(picked.mood),
      itemBuilder: (context) => [
        for (final m in <Mood?>[null, ...Mood.values])
          PopupMenuItem(
            value: (mood: m),
            child: Semantics(
              selected: m == mood,
              child: MoodTag(mood: m, style: Theme.of(context).textTheme.bodyMedium),
            ),
          ),
      ],
      child: Semantics(
        button: true,
        label: '心情：${moodLabel(mood)}',
        excludeSemantics: true,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: c.surface2,
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              MoodTag(mood: mood),
              Icon(Icons.arrow_drop_down_rounded, size: 20, color: c.muted),
            ],
          ),
        ),
      ),
    );
  }
}
