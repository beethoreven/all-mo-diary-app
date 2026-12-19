import 'dart:convert';

/// Where a font may be downloaded from. The address comes from the backend with the font list, and so
/// does the hash it is checked against: a compromised backend or database could otherwise make every
/// phone download a file of its choosing and hand it to the font parser. Only the fonts repository's
/// release for this app passes (router-backend apps/all_mo_diary/github_release.py uploads to the
/// release tagged "all-mo-diary" of the repo in ALL_MO_DIARY__FONTS_REPO, beethoreven/general-fonts).
/// GitHub answers such an address with a redirect to its file host; that is followed as usual.
abstract final class FontLinks {
  static const release = '/beethoreven/general-fonts/releases/download/all-mo-diary/';

  /// Judges the address exactly as it is downloaded (FontManager): not a tidied copy of it.
  static bool allowed(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.hasPort || uri.userInfo.isNotEmpty) return false;
    if (uri.host.toLowerCase() != 'github.com' || uri.hasQuery || uri.hasFragment) return false;
    final segments = uri.pathSegments;
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..' || s.contains('/'))) return false;
    // One file name right under the release; GitHub's owner and repo names ignore case.
    final path = uri.path;
    final cut = path.lastIndexOf('/') + 1;
    return path.substring(0, cut).toLowerCase() == release && cut < path.length;
  }
}

/// One font from the published font list (backend apps/all_mo_diary/fonts.py → daily check).
class FontInfo {
  const FontInfo({
    required this.id,
    required this.name,
    required this.sort,
    required this.disabled,
    required this.licensed,
    required this.downloadUrl,
    required this.downloadBytes,
    required this.downloadSha256,
    required this.fontBytes,
    required this.fontSha256,
    this.attribution = '',
  });

  final int id;

  /// The display name set in the admin console (not the name inside the font file).
  final String name;
  final int sort;

  /// Disabled fonts stay in the list so diaries that use them still show the name, but can't be installed.
  final bool disabled;
  final bool licensed;

  /// The font's source and licence statement, written in the admin console and shown as written
  /// wherever the font is offered: some licences only allow a font to be used with it. Empty when
  /// the font needs none, or when the list was published without this key.
  final String attribution;
  final String downloadUrl;
  final int downloadBytes;
  final String downloadSha256;

  /// Size on the phone once installed (shown next to each font).
  final int fontBytes;
  final String fontSha256;

  /// Can be installed: not switched off, and from where fonts may come ([FontLinks]).
  bool get installable => !disabled && FontLinks.allowed(downloadUrl);

  /// The family name used in diaries (Quill's font attribute) and with Flutter's FontLoader.
  String get family => 'amdfont$id';

  static FontInfo? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, Object?>();
    final id = m['id'], name = m['name'];
    if (id is! int || name is! String) return null;
    int i(String k) => m[k] is int ? m[k] as int : 0;
    String s(String k) => m[k] is String ? m[k] as String : '';
    return FontInfo(
      id: id,
      name: name,
      sort: i('sort'),
      disabled: m['disabled'] == true,
      licensed: m['licensed'] == true,
      downloadUrl: s('download_url'),
      downloadBytes: i('download_bytes'),
      downloadSha256: s('download_sha256'),
      fontBytes: i('font_bytes'),
      fontSha256: s('font_sha256'),
      attribution: s('attribution').trim(),
    );
  }
}

/// The font list this phone last received, and its version.
class FontCatalog {
  const FontCatalog(this.version, this.fonts);

  static const empty = FontCatalog(null, []);

  final String? version;

  /// Sorted by the admin's order.
  final List<FontInfo> fonts;

  FontInfo? byFamily(String family) {
    for (final f in fonts) {
      if (f.family == family) return f;
    }
    return null;
  }

  static FontCatalog decode(String? stored) {
    if (stored == null) return empty;
    try {
      final m = (jsonDecode(stored) as Map).cast<String, Object?>();
      final list = ((m['content'] as Map?)?['fonts'] as List?) ?? const [];
      final fonts = [for (final f in list) ?FontInfo.tryParse(f)]..sort((a, b) => a.sort.compareTo(b.sort));
      return FontCatalog(m['version'] as String?, fonts);
    } catch (_) {
      return empty;
    }
  }
}
