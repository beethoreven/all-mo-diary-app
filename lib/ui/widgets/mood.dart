// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../domain/mood.dart';
import '../theme.dart';

String moodLabel(Mood? mood) => mood?.label ?? Mood.noneLabel;

/// The face of a mood. The dotted face of no mood is dark lines on nothing, so in the dark theme it gets
/// a light disc behind it.
class MoodFace extends StatelessWidget {
  const MoodFace({super.key, required this.mood, this.size = 22});

  final Mood? mood;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: mood == null && Theme.of(context).brightness == Brightness.dark
            ? const BoxDecoration(color: Color(0xFFF3EBDD), shape: BoxShape.circle)
            : null,
        child: Image.asset(
          'assets/moods/${mood?.code ?? 'none'}.png',
          filterQuality: FilterQuality.medium,
          excludeFromSemantics: true,
        ),
      );
}

/// A face and the mood's word side by side.
class MoodTag extends StatelessWidget {
  const MoodTag({super.key, required this.mood});

  final Mood? mood;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MoodFace(mood: mood),
          const SizedBox(width: 6),
          Text(moodLabel(mood), style: Theme.of(context).textTheme.labelMedium),
        ],
      );
}

/// Every mood to choose from, 「無」 first, in rows of four: a list of thirteen is taller than the screen.
class _MoodGrid extends PopupMenuEntry<({Mood? mood})> {
  const _MoodGrid({required this.chosen});

  final Mood? chosen;

  static const _columns = 4;
  static const _tile = Size(62, 64);

  @override
  double get height => _tile.height * ((Mood.values.length + 1) / _columns).ceil();

  /// Not one value: the chosen face is marked in the grid instead.
  @override
  bool represents(({Mood? mood})? value) => false;

  @override
  State<_MoodGrid> createState() => _MoodGridState();
}

class _MoodGridState extends State<_MoodGrid> {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: SizedBox(
        width: _MoodGrid._tile.width * _MoodGrid._columns,
        child: Wrap(
          children: [
            for (final m in <Mood?>[null, ...Mood.values])
              Semantics(
                button: true,
                selected: m == widget.chosen,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => Navigator.pop(context, (mood: m)),
                  child: Container(
                    width: _MoodGrid._tile.width,
                    height: _MoodGrid._tile.height,
                    decoration: m == widget.chosen
                        ? BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(12))
                        : null,
                    alignment: Alignment.center,
                    // Shrinks instead of overflowing at large system font sizes.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          MoodFace(mood: m, size: 30),
                          const SizedBox(height: 4),
                          Text(moodLabel(m), style: Theme.of(context).textTheme.labelMedium),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The small box at the end of the title while writing: shows the chosen mood (「無」 by default)
/// and opens the moods to choose from.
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
      position: PopupMenuPosition.under,
      color: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      onSelected: (picked) => onChanged(picked.mood),
      itemBuilder: (context) => [_MoodGrid(chosen: mood)],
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
