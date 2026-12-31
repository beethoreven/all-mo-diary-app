/// How the writer felt that day. A diary without one stores null and shows 「無」.
enum Mood {
  calm('calm', '平靜'),
  happy('happy', '開心'),
  angry('angry', '憤怒'),
  gloomy('gloomy', '憂鬱'),
  upset('upset', '難受'),
  nervous('nervous', '緊張'),
  joyful('joyful', '愉悅'),
  funny('funny', '好笑'),
  blissful('blissful', '幸福'),
  cute('cute', '可愛'),
  tired('tired', '累累'),
  touched('touched', '感動');

  const Mood(this.code, this.label);

  /// How the mood is stored in the database, the cloud copy and export files.
  final String code;
  final String label;

  /// The label shown when no mood is chosen.
  static const noneLabel = '無';

  /// null for null and for codes this version doesn't know.
  static Mood? tryParse(Object? code) {
    for (final m in values) {
      if (m.code == code) return m;
    }
    return null;
  }
}
