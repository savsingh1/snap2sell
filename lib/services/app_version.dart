import 'package:package_info_plus/package_info_plus.dart';

/// Resolves the app's real package version at runtime so surfaces that
/// display it (the Profile footer) can never drift from the shipped
/// build again — the footer previously hardcoded "v0.1.0" while the
/// package was already at 0.1.1.
class AppVersion {
  const AppVersion._();

  /// The label shown when the platform lookup fails or reports no
  /// version. Identical to the text the footer hardcoded before the
  /// runtime lookup existed.
  static const String fallbackFooterLabel =
      'Snap2Sell v0.1.0 • Snap it. Sell it. Done.';

  /// The Profile footer label with the real package version, e.g.
  /// "Snap2Sell v0.1.1 • Snap it. Sell it. Done.". Falls back to
  /// [fallbackFooterLabel] on any lookup failure.
  static Future<String> footerLabel() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isEmpty) return fallbackFooterLabel;
      return 'Snap2Sell v${info.version} • Snap it. Sell it. Done.';
    } catch (_) {
      return fallbackFooterLabel;
    }
  }
}
