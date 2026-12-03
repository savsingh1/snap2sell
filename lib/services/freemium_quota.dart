import 'package:shared_preferences/shared_preferences.dart';

/// Freemium listing allowance: how many listings a free user may
/// finalize per calendar month, and the on-device record of how many
/// they have used.
///
/// The allowance is a count of FINALIZED listings (a draft saved to the
/// dashboard — see AppState.saveCurrentItem), not of photos or
/// analyses: photographing an item and viewing its analysis is part of
/// that item's one listing. Deleting a draft never refunds the
/// allowance.
///
/// Persistence is a count plus the year-month it belongs to, in
/// SharedPreferences (the same store the app uses for items and payout
/// preferences). When the stored month is not the current month the
/// effective count is zero — the allowance resets on the first of the
/// month, and the next finalization writes the new month. The record is
/// per device install (there is no account system yet), so a reinstall
/// resets it; that limitation is accepted and recorded in the freemium
/// spec.
///
/// This class only counts. Whether the count is ENFORCED is decided by
/// the caller (AppState): enforcement mirrors store billing exactly and
/// applies only in a build with store products configured.
class FreemiumQuota {
  FreemiumQuota({DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// THE free allowance: finalized listings per calendar month.
  ///
  /// This is the single place the number lives (the freemium spec,
  /// snap2sell-freemium-spec-2026-12-03.md). Changing the free tier
  /// means changing this constant and nothing else.
  static const int freeListingsPerMonth = 2;

  static const String _countKey = 'snap2sell_free_listings_count';
  static const String _monthKey = 'snap2sell_free_listings_month';

  /// Injectable clock so tests can pin and move the calendar.
  final DateTime Function() _now;

  int _storedCount = 0;
  String? _storedMonth;

  static String _monthOf(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}';

  String get _currentMonth => _monthOf(_now());

  /// Listings finalized in the CURRENT calendar month. A stored count
  /// from an earlier month reads as zero (the monthly reset).
  int get usedThisMonth => _storedMonth == _currentMonth ? _storedCount : 0;

  /// Free listings still available this month.
  int get remaining {
    final left = freeListingsPerMonth - usedThisMonth;
    return left < 0 ? 0 : left;
  }

  bool get hasFreeListingLeft => usedThisMonth < freeListingsPerMonth;

  /// Loads the persisted count. Safe to call on every app start; a
  /// missing or unreadable record simply starts at zero.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _storedCount = prefs.getInt(_countKey) ?? 0;
    _storedMonth = prefs.getString(_monthKey);
  }

  /// Records one finalized listing in the current month and persists
  /// it. When the stored month has rolled over, the count restarts at
  /// one under the new month.
  Future<void> recordFinalization() async {
    final month = _currentMonth;
    _storedCount = _storedMonth == month ? _storedCount + 1 : 1;
    _storedMonth = month;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_countKey, _storedCount);
    await prefs.setString(_monthKey, month);
  }
}
