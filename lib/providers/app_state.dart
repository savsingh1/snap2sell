import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ai_analysis_result.dart';
import '../models/item.dart';
import '../services/account_service.dart';
import '../services/ai_logger.dart';
import '../services/ai_service.dart';
import '../services/billing_service.dart';
import '../services/freemium_quota.dart';
import '../services/image_service.dart';
import '../services/listing_service.dart';
import '../services/real_estate/permit_adapters.dart';
import '../services/real_estate/property_models.dart';
import '../services/real_estate/real_estate_ai_service.dart';
import '../services/storage_service.dart';

/// Labels shown on the Processing screen while the AI pipeline runs.
const List<String> kAnalysisSteps = [
  'Identifying item…',
  'Assessing condition…',
  'Fetching market prices…',
  'Writing your listing…',
];

/// Single source of truth for the app (wired with `provider`).
/// Owns the item list, the in-progress listing, and the AI pipeline.
class AppState extends ChangeNotifier {
  AppState({
    StorageService? storage,
    ListingService? listing,
    AiService? aiService,
    ImagePicker? imagePicker,
    ImageService? imageService,
    BillingService? billing,
    FreemiumQuota? freemiumQuota,
    AccountService? accountService,
  })  : _billing = billing,
        _accountService = accountService,
        _quota = freemiumQuota ?? FreemiumQuota(),
        _storage = storage ?? LocalStorageService(),
        _listing = listing ?? ListingService(),
        // Workstream B: the default pipeline is wrapped with the additive
        // real-estate decorator. Non-real-estate results pass through
        // byte-identical; injected test doubles bypass the wrapper entirely.
        _aiService = aiService ??
            RealEstateAiService(
              AiServiceFactory.create(),
              // Valuation Phase 0: permits are served by the live
              // per-municipality open-data adapters; every other
              // real-estate source keeps its honest placeholder.
              providers: realEstateProvidersPhase0(),
            ),
        _imagePicker = imagePicker ?? ImagePicker(),
        _imageService = imageService ?? ImageService();

  final StorageService _storage;
  final ListingService _listing;
  final AiService _aiService;
  final ImagePicker _imagePicker;
  final ImageService _imageService;

  /// Store billing service, when one was injected (tests). The real one
  /// is created lazily by the [billing] getter.
  BillingService? _billing;

  /// Accounts service, when one was injected (tests). The real one is
  /// created lazily by the [account] getter.
  AccountService? _accountService;

  /// Freemium listing allowance record (finalized listings this
  /// calendar month). Always tracked in memory; only consulted — and
  /// only counted into — when billing is configured. See
  /// [freemiumQuotaEnforced].
  final FreemiumQuota _quota;

  List<Item> _items = [];
  Item? _currentItem;

  /// Raw bytes of the photo being analyzed. On web there is no app-documents
  /// directory, so the photo lives in memory for the session instead.
  Uint8List? _currentPhotoBytes;

  /// Extra photos added from the review screen (up to [maxPhotosPerListing]
  /// total including the main photo). Bytes may be null until lazy-loaded
  /// from [_extraPhotoPaths] on demand.
  final List<Uint8List?> _extraPhotoBytes = [];
  final List<String> _extraPhotoPaths = [];

  /// Cap on photos per listing (main + extras).
  static const int maxPhotosPerListing = 5;

  /// Raw photo bytes for the item currently being analyzed (null until a
  /// photo is picked). Used for display and sharing on web.
  Uint8List? get currentPhotoBytes => _currentPhotoBytes;

  /// Paths of the extra photos (in addition to the main [Item.photoPath]).
  List<String> get extraPhotoPaths => List<String>.unmodifiable(_extraPhotoPaths);

  /// Total photo count for the current listing (main + extras).
  int get photoCount => 1 + _extraPhotoPaths.length;

  bool get canAddMorePhotos => photoCount < maxPhotosPerListing;

  bool _loaded = false;
  bool _isAnalyzing = false;
  int _analysisStep = 0;
  String? _analysisError;

  /// Soft follow-up shown after a successful Apple/Tesla product-family
  /// identification (exact variant unknown). The listing IS created — this
  /// is guidance, not a block. Null for ordinary exact identifications.
  String? _partialNotice;

  /// Perfection-loop: set when a multi-photo analysis found a photo that
  /// does not match the primary item. The listing IS created from the
  /// primary item — this is a dismissible warning banner on the review
  /// screen, never a block. Null when every photo matched.
  String? _photoMismatchWarning;

  /// Platforms the user ticked on the Price & Platforms screen.
  final Set<String> selectedPlatforms = {
    Marketplace.facebook.name,
    Marketplace.ebay.name,
  };

  // ----- getters ---------------------------------------------------------

  List<Item> get items => List<Item>.unmodifiable(_items);
  Item? get currentItem => _currentItem;
  bool get isLoaded => _loaded;
  bool get isAnalyzing => _isAnalyzing;
  int get analysisStep => _analysisStep;
  String? get analysisError => _analysisError;
  String? get partialNotice => _partialNotice;
  String? get photoMismatchWarning => _photoMismatchWarning;
  ListingService get listingService => _listing;

  /// Real-estate property report for the current analysis, when the photo
  /// was detected as residential real estate (Workstream B). Null for
  /// ordinary product listings. Reports are session-scoped — they are not
  /// persisted with the saved item (future work).
  PropertyValuationReport? get propertyReport {
    final svc = _aiService;
    return svc is RealEstateAiService ? svc.lastPropertyReport : null;
  }

  /// Confirms the property address for the real-estate flow. The address
  /// is user-entered only — NEVER inferred from the photo. Re-runs the
  /// valuation and refreshes the current item's title/description.
  Future<void> setPropertyAddress(PropertyAddress address) async {
    final svc = _aiService;
    final item = _currentItem;
    if (svc is! RealEstateAiService || item == null) return;
    final result = await svc.attachAddress(address);
    _currentItem = item.copyWith(
      title: result.title,
      description: result.description,
    );
    notifyListeners();
  }

  /// Sum of suggested prices across non-sold items (dashboard summary).
  double get estimatedInventoryValue => _items
      .where((i) => i.status != ListingStatus.sold)
      .fold(0.0, (sum, i) => sum + i.suggestedPrice);

  List<Item> get recentItems => _items.take(10).toList();

  // ----- lifecycle -------------------------------------------------------

  Future<void> init() async {
    _items = await _storage.loadItems();
    await _loadPayoutPrefs();
    await _quota.load();
    // Store billing initialises with the rest of the app. With no
    // product ids configured it settles into its not-configured state
    // without touching the store. A billing failure must never break
    // the free app, so anything unexpected is swallowed here — billing
    // errors live in the billing state, not in app startup.
    try {
      billing.addListener(notifyListeners);
      await billing.initialise();
    } catch (_) {
      // Optional plumbing; the free app loads regardless.
    }
    // The app is usable from here: mark it loaded BEFORE the accounts
    // session restore below, so a slow or hung restore (Keychain read,
    // dead network) can never hold up the first screens. The restore
    // result lands with its own notify when it resolves.
    _loaded = true;
    notifyListeners();
    // Accounts: restore the signed-in session when this build has an
    // accounts endpoint. Unconfigured builds skip this entirely, and a
    // restore failure (offline, dead token) simply leaves the user
    // signed out — the app is fully usable either way.
    try {
      _accountUsername = await account.restoreSession();
      if (_accountUsername != null) notifyListeners();
    } catch (_) {
      _accountUsername = null;
    }
  }

  Future<void> _persist() => _storage.saveItems(_items);

  // ----- payout preferences ------------------------------------------------
  // How the seller wants to be paid. Sales happen on the marketplaces, so
  // this is preference info (e-transfer details, notes), not payment
  // processing — Snap2Sell never touches the money.

  static const String _prefsEmailKey = 'snap2sell_payout_email';
  static const String _prefsPhoneKey = 'snap2sell_payout_phone';
  static const String _prefsNoteKey = 'snap2sell_payout_note';

  String _payoutEmail = '';
  String _payoutPhone = '';
  String _payoutNote = '';

  String get payoutEmail => _payoutEmail;
  String get payoutPhone => _payoutPhone;
  String get payoutNote => _payoutNote;

  bool get hasPayoutPrefs =>
      _payoutEmail.isNotEmpty ||
      _payoutPhone.isNotEmpty ||
      _payoutNote.isNotEmpty;

  // ----- store billing -----------------------------------------------------
  // Optional paid-tier plumbing. Fully inert unless product ids were
  // configured at build time (SNAP2SELL_PRODUCT_IDS) — see
  // docs/store-billing.md. The one gate built on it is the freemium
  // listing quota below, which is itself inert in an unconfigured
  // build and reads only the VERIFIED entitlement.

  /// The billing service. Created lazily so merely constructing
  /// [AppState] never touches the store layer.
  BillingService get billing => _billing ??= BillingService.fromAppConfig();

  /// True when store products were configured at build time. Purchase
  /// UI (the Profile tile, the premium screen) exists only then.
  bool get billingConfigured => billing.isConfigured;

  /// Client-side entitlement record: the store says this device owns
  /// at least one configured product. NOT proof of payment — see
  /// [BillingService.hasVerifiedEntitlement] before gating anything.
  bool get hasPremiumEntitlement => billing.hasEntitlement;

  // ----- accounts -----------------------------------------------------------
  // Optional username accounts (functions/accounts/). Config-gated
  // exactly like billing: with no ACCOUNTS_URL at build time nothing
  // here is reachable, no account UI exists, and the app behaves
  // exactly as the account-less app. Signing in is never required —
  // listings stay on the device, signed in or out.

  /// The accounts service. Created lazily so merely constructing
  /// [AppState] never touches the network or secure storage.
  AccountService get account => _accountService ??=
      AccountService.fromAppConfig();

  /// True when an accounts endpoint was configured at build time.
  /// Account UI (the Profile section) exists only then.
  bool get accountsConfigured => account.isConfigured;

  String? _accountUsername;

  /// The signed-in username (display case), or null when signed out.
  String? get accountUsername => _accountUsername;

  bool get isSignedIn => _accountUsername != null;

  /// Creates an account and signs in with it. Returns the service
  /// result so the UI can show the server's reason on failure.
  Future<AccountResult> signUp({
    required String username,
    required String password,
    String? email,
  }) async {
    final result = await account.register(
      username: username,
      password: password,
      email: email,
    );
    if (result.ok) {
      _accountUsername = result.username;
      notifyListeners();
    }
    return result;
  }

  /// Signs in to an existing account.
  Future<AccountResult> signIn({
    required String username,
    required String password,
  }) async {
    final result =
        await account.login(username: username, password: password);
    if (result.ok) {
      _accountUsername = result.username;
      notifyListeners();
    }
    return result;
  }

  /// Signs out on this device. The account itself still exists.
  Future<void> signOutAccount() async {
    await account.signOut();
    _accountUsername = null;
    notifyListeners();
  }

  /// Permanently deletes the account (the server re-verifies the
  /// password). On success this device is signed out. Listings on the
  /// device are unaffected — they were never the server's.
  Future<AccountResult> deleteAccount({required String password}) async {
    final result = await account.deleteAccount(password: password);
    if (result.ok) {
      _accountUsername = null;
      notifyListeners();
    }
    return result;
  }

  // ----- freemium listing quota -------------------------------------------
  // Config-gated exactly like billing (docs/store-billing.md): in the
  // default build (no SNAP2SELL_PRODUCT_IDS) nothing here is enforced,
  // nothing is counted, and no quota UI exists — the app behaves exactly
  // as the free app. When billing IS configured, a free user may
  // finalize [FreemiumQuota.freeListingsPerMonth] listing(s) per
  // calendar month; starting a new listing at the cap routes to the
  // Premium screen (see capture_helpers.dart) unless the user holds a
  // VERIFIED entitlement.

  /// True when the freemium quota is enforced in this build — exactly
  /// when store products were configured at build time, mirroring
  /// [billingConfigured].
  bool get freemiumQuotaEnforced => billing.isConfigured;

  /// Listings finalized in the current calendar month, as recorded by
  /// the quota. Meaningful only when [freemiumQuotaEnforced].
  int get freeListingsUsedThisMonth => _quota.usedThisMonth;

  /// Free listings left this month, or null when there is nothing to
  /// show: the quota is not enforced in this build, or the user holds a
  /// verified entitlement (their listings are unlimited).
  int? get freeListingsRemaining {
    if (!freemiumQuotaEnforced || billing.hasVerifiedEntitlement) {
      return null;
    }
    return _quota.remaining;
  }

  /// True when starting a NEW listing is allowed. Always true in an
  /// unconfigured build. At the monthly cap, only a verified
  /// entitlement lifts the gate — the client-side ownership record
  /// ([hasPremiumEntitlement]) never does.
  bool get canStartNewListing =>
      !freemiumQuotaEnforced ||
      billing.hasVerifiedEntitlement ||
      _quota.hasFreeListingLeft;

  Future<void> _loadPayoutPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    _payoutEmail = prefs.getString(_prefsEmailKey) ?? '';
    _payoutPhone = prefs.getString(_prefsPhoneKey) ?? '';
    _payoutNote = prefs.getString(_prefsNoteKey) ?? '';
  }

  Future<void> savePayoutPrefs({
    required String email,
    required String phone,
    required String note,
  }) async {
    _payoutEmail = email.trim();
    _payoutPhone = phone.trim();
    _payoutNote = note.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsEmailKey, _payoutEmail);
    await prefs.setString(_prefsPhoneKey, _payoutPhone);
    await prefs.setString(_prefsNoteKey, _payoutNote);
    notifyListeners();
  }

  // ----- capture → analysis flow -----------------------------------------

  /// Picks a photo from [source], copies it into app documents (so it
  /// survives cache clears), and runs the AI pipeline. Returns the finished
  /// [Item], or null when the user cancelled the picker.
  Future<Item?> pickAndAnalyze(ImageSource source) async {
    final picked = await _imagePicker.pickImage(
      source: source,
      maxWidth: 1600,
      imageQuality: 85,
    );
    if (picked == null) return null; // user cancelled

    final bytes = await picked.readAsBytes();
    // Web has no app-documents directory: keep the photo in memory and use
    // the picker's blob path for reference only.
    final savedPath =
        kIsWeb ? picked.path : await _copyToDocuments(File(picked.path));

    return analyzePhotoBytes(bytes, savedPath: savedPath);
  }

  /// Runs the AI pipeline on raw photo [bytes]. The photo is compressed and
  /// normalized first (see [ImageService]), then sent to the backend.
  /// Separated from [pickAndAnalyze] so the analysis/failure path is
  /// unit-testable without the image picker or filesystem.
  @visibleForTesting
  Future<Item?> analyzePhotoBytes(
    Uint8List bytes, {
    required String savedPath,
  }) async {
    _currentPhotoBytes = bytes;
    // A fresh analysis starts a fresh photo set: extras from any previous
    // listing are dropped.
    _extraPhotoBytes.clear();
    _extraPhotoPaths.clear();
    _currentItem = Item(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      photoPath: savedPath,
      title: 'Analyzing…',
      category: 'Miscellaneous',
      condition: ItemCondition.good,
      priceLow: 0,
      priceHigh: 0,
      suggestedPrice: 0,
      description: '',
    );
    _isAnalyzing = true;
    _analysisStep = 0;
    _analysisError = null;
    _partialNotice = null;
    _photoMismatchWarning = null;
    notifyListeners();

    try {
      // Phase 3: normalize the photo (EXIF orientation, longest side 1536,
      // JPEG q80) so giant camera images never break the upload and the
      // backend always gets a clean, honest MIME type.
      final processed = _imageService.process(bytes);
      final result = await _runPipelineWithSteps(processed.bytes);
      _partialNotice = result.partialNotice;
      _photoMismatchWarning = result.photoMismatchWarning.isNotEmpty
          ? result.photoMismatchWarning
          : null;
      _currentItem = _currentItem!.copyWith(
        title: result.title,
        category: result.category,
        condition: result.condition,
        priceLow: result.priceLow,
        priceHigh: result.priceHigh,
        suggestedPrice: result.suggestedPrice,
        description: result.description,
        status: ListingStatus.draft,
      );
    } on ImageProcessingException {
      _handleAnalysisFailure(AiServiceException(
        'Unreadable photo.',
        category: AiErrorCategory.badImage,
      ));
    } on AiServiceException catch (e) {
      // Live backend failed — never invent a listing. Keep the photo and any
      // user-entered details, clear AI placeholders, and surface a friendly,
      // non-technical reason so the user can retry or enter details manually.
      _handleAnalysisFailure(e);
    } finally {
      _isAnalyzing = false;
      notifyListeners();
    }

    return _currentItem;
  }

  /// Re-runs AI analysis on the current photo, preserving anything the user
  /// has typed. Called from the "Retry analysis" button after a failure.
  Future<void> retryAnalysis() async {
    final bytes = _currentPhotoBytes;
    if (bytes == null || _currentItem == null || _isAnalyzing) return;
    _isAnalyzing = true;
    _analysisStep = 0;
    _analysisError = null;
    _partialNotice = null;
    _photoMismatchWarning = null;
    notifyListeners();
    try {
      // Compress the original photo again (same as the first attempt).
      final processed = _imageService.process(bytes);
      final result = await _runPipelineWithSteps(processed.bytes);
      _partialNotice = result.partialNotice;
      _photoMismatchWarning = result.photoMismatchWarning.isNotEmpty
          ? result.photoMismatchWarning
          : null;
      _currentItem = _currentItem!.copyWith(
        title: result.title,
        category: result.category,
        condition: result.condition,
        priceLow: result.priceLow,
        priceHigh: result.priceHigh,
        suggestedPrice: result.suggestedPrice,
        description: result.description,
        status: ListingStatus.draft,
      );
    } on ImageProcessingException {
      _handleAnalysisFailure(AiServiceException(
        'Unreadable photo.',
        category: AiErrorCategory.badImage,
      ));
    } on AiServiceException catch (e) {
      _handleAnalysisFailure(e);
    } finally {
      _isAnalyzing = false;
      notifyListeners();
    }
  }

  /// Dismisses the analysis error banner so the user can enter details
  /// manually. The photo and any typed values are preserved.
  void clearAnalysisError() {
    _analysisError = null;
    notifyListeners();
  }

  /// Dismisses the partial-identification banner (Continue listing / Add
  /// model photo / Enter details manually). The created listing is kept.
  void dismissPartialNotice() {
    _partialNotice = null;
    notifyListeners();
  }

  /// Dismisses the photo-mismatch warning banner. The created listing
  /// (built from the primary item) is kept exactly as it is.
  void dismissPhotoMismatchWarning() {
    _photoMismatchWarning = null;
    notifyListeners();
  }

  // ----- multi-photo ------------------------------------------------------
  // Optional addition: after the first photo is analyzed, the user can add
  // up to 4 more photos from the review screen and re-run the analysis on
  // all of them. The single-photo capture flow above is unchanged.

  /// Adds one more photo to the current listing from [source]. Returns false
  /// when the user cancelled or the 5-photo cap is reached.
  Future<bool> addPhoto(ImageSource source) async {
    if (!canAddMorePhotos || _currentItem == null) return false;
    final picked = await _imagePicker.pickImage(
      source: source,
      maxWidth: 1600,
      imageQuality: 85,
    );
    if (picked == null) return false; // user cancelled
    final bytes = await picked.readAsBytes();
    final savedPath =
        kIsWeb ? picked.path : await _copyToDocuments(File(picked.path));
    _extraPhotoBytes.add(bytes);
    _extraPhotoPaths.add(savedPath);
    notifyListeners();
    return true;
  }

  /// Removes an extra photo (index into the extras, not counting the main
  /// photo). The main photo itself cannot be removed.
  void removeExtraPhotoAt(int index) {
    if (index < 0 || index >= _extraPhotoPaths.length) return;
    _extraPhotoBytes.removeAt(index);
    _extraPhotoPaths.removeAt(index);
    notifyListeners();
  }

  /// Reorders extra photos (used by drag-reorder in the thumbnail strip).
  void moveExtraPhoto(int from, int to) {
    if (from < 0 ||
        from >= _extraPhotoPaths.length ||
        to < 0 ||
        to >= _extraPhotoPaths.length) {
      return;
    }
    final path = _extraPhotoPaths.removeAt(from);
    final bytes = _extraPhotoBytes.removeAt(from);
    _extraPhotoPaths.insert(to, path);
    _extraPhotoBytes.insert(to, bytes);
    notifyListeners();
  }

  /// Photo bytes for every photo in the listing, main first. Extras are
  /// lazy-loaded from disk when their in-memory bytes are unavailable
  /// (e.g. after reopening a saved listing).
  Future<List<Uint8List>> _gatherAllPhotoBytes() async {
    final out = <Uint8List>[];
    var main = _currentPhotoBytes;
    if (main == null && !kIsWeb && _currentItem != null) {
      try {
        main = await File(_currentItem!.photoPath).readAsBytes();
        _currentPhotoBytes = main;
      } catch (_) {
        // leave null — the photo may genuinely be gone
      }
    }
    if (main != null) out.add(main);
    for (var i = 0; i < _extraPhotoPaths.length; i++) {
      var b = _extraPhotoBytes[i];
      if (b == null && !kIsWeb) {
        try {
          b = await File(_extraPhotoPaths[i]).readAsBytes();
          _extraPhotoBytes[i] = b;
        } catch (_) {
          // skip unreadable extras
        }
      }
      if (b != null && b.isNotEmpty) out.add(b);
    }
    return out;
  }

  /// Re-runs AI analysis using ALL photos of the current listing. Called
  /// from the review screen after the user adds photos. Anything the user
  /// typed is preserved, exactly like [retryAnalysis].
  Future<void> reanalyzeWithPhotos() async {
    if (_currentItem == null || _isAnalyzing) return;
    final photos = await _gatherAllPhotoBytes();
    if (photos.isEmpty) return;
    _isAnalyzing = true;
    _analysisStep = 0;
    _analysisError = null;
    _partialNotice = null;
    _photoMismatchWarning = null;
    notifyListeners();
    try {
      final processed =
          photos.map((p) => _imageService.process(p).bytes).toList();
      final result = await _runMultiPipelineWithSteps(processed);
      _partialNotice = result.partialNotice;
      _photoMismatchWarning = result.photoMismatchWarning.isNotEmpty
          ? result.photoMismatchWarning
          : null;
      _currentItem = _currentItem!.copyWith(
        title: result.title,
        category: result.category,
        condition: result.condition,
        priceLow: result.priceLow,
        priceHigh: result.priceHigh,
        suggestedPrice: result.suggestedPrice,
        description: result.description,
        status: ListingStatus.draft,
      );
    } on ImageProcessingException {
      _handleAnalysisFailure(AiServiceException(
        'Unreadable photo.',
        category: AiErrorCategory.badImage,
      ));
    } on AiServiceException catch (e) {
      _handleAnalysisFailure(e);
    } finally {
      _isAnalyzing = false;
      notifyListeners();
    }
  }

  /// Multi-photo twin of [_runPipelineWithSteps]: same animated steps, but
  /// calls [AiService.analyzeItems]. The per-photo processing already
  /// happened, so the cap here covers the backend round trip for up to 5
  /// photos (longer than the single-photo cap).
  Future<AiAnalysisResult> _runMultiPipelineWithSteps(
      List<Uint8List> photoBytesList) async {
    final pending = _aiService
        .analyzeItems(photoBytesList)
        .timeout(const Duration(seconds: 150), onTimeout: () {
      throw AiServiceException(
        'The AI service is taking too long to respond. '
        'Please check your connection and try again.',
      );
    });
    unawaited(pending.then<void>((_) {}, onError: (_) {}));
    for (var i = 0; i < kAnalysisSteps.length; i++) {
      _analysisStep = i;
      notifyListeners();
      if (i == kAnalysisSteps.length - 1) {
        final result = await pending;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return result;
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    return pending;
  }

  /// Failure path shared by [pickAndAnalyze] and [retryAnalysis]: the photo
  /// and user-entered details survive, AI placeholders are cleared, and no
  /// demo/fake listing is ever generated.
  ///
  /// SECURITY: only [AiServiceException.friendlyMessage] reaches the UI.
  /// Raw error text (which could contain URLs or technical details) is
  /// logged internally via [AiLogger] and never shown to the user.
  void _handleAnalysisFailure(AiServiceException e) {
    AiLogger.failure(
      category: e.category,
      durationMs: 0,
      attempts: 0,
      detail: 'ui-surfaced',
    );
    final currentTitle = _currentItem?.title;
    _currentItem = _currentItem?.copyWith(
      title: (currentTitle == null || currentTitle == 'Analyzing…')
          ? ''
          : currentTitle,
      description: '',
      priceLow: 0,
      priceHigh: 0,
      suggestedPrice: 0,
      status: ListingStatus.draft,
    );
    _analysisError = e.friendlyMessage;
  }

  /// Drives the visible step indicator while the AI call runs.
  Future<AiAnalysisResult> _runPipelineWithSteps(Uint8List photoBytes) async {
    // Overall cap: the model fallback chain can otherwise grind through
    // per-model timeouts for ~3 minutes on a bad day. Fail fast with the
    // honest error path (retry / manual entry) instead of spinning forever.
    final pending =
        _aiService.analyzeItem(photoBytes).timeout(const Duration(seconds: 75),
            onTimeout: () {
      throw AiServiceException(
        'The AI service is taking too long to respond. '
        'Please check your connection and try again.',
      );
    });
    // Guard: if the AI fails fast, the error would otherwise sit unhandled
    // while the step animation plays. This marks it handled; the await
    // below still receives the same outcome.
    unawaited(pending.then<void>((_) {}, onError: (_) {}));
    // Walk the visible steps; the real AI result is awaited on the final step
    // so the progress UI feels alive even when the backend is fast.
    for (var i = 0; i < kAnalysisSteps.length; i++) {
      _analysisStep = i;
      notifyListeners();
      if (i == kAnalysisSteps.length - 1) {
        final result = await pending;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return result;
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    // Unreachable: the loop always returns on its final iteration.
    return pending;
  }

  Future<String> _copyToDocuments(File source) async {
    final dir = await getApplicationDocumentsDirectory();
    final photosDir = Directory('${dir.path}/photos');
    if (!await photosDir.exists()) {
      await photosDir.create(recursive: true);
    }
    final ext = source.path.split('.').last.toLowerCase();
    final safeExt = ['jpg', 'jpeg', 'png', 'heic', 'webp'].contains(ext)
        ? ext
        : 'jpg';
    final dest =
        File('${photosDir.path}/${DateTime.now().microsecondsSinceEpoch}.$safeExt');
    await source.copy(dest.path);
    return dest.path;
  }

  // ----- editing the current listing --------------------------------------

  void updateCurrentItem({
    String? title,
    String? category,
    ItemCondition? condition,
    double? priceLow,
    double? priceHigh,
    double? suggestedPrice,
    String? description,
  }) {
    if (_currentItem == null) return;
    _currentItem = _currentItem!.copyWith(
      title: title,
      category: category,
      condition: condition,
      priceLow: priceLow,
      priceHigh: priceHigh,
      suggestedPrice: suggestedPrice,
      description: description,
    );
    notifyListeners();
  }

  void togglePlatform(String name) {
    if (selectedPlatforms.contains(name)) {
      selectedPlatforms.remove(name);
    } else {
      selectedPlatforms.add(name);
    }
    notifyListeners();
  }

  /// Saves the current item into the library (insert or update).
  ///
  /// FREEMIUM: the FIRST save of a draft is its finalization — the
  /// moment it lands on the dashboard — and is the one event the
  /// monthly free-listing quota counts (see [FreemiumQuota]). Later
  /// saves of the same draft (edits, the Price & Platforms save) are
  /// updates and never count again. Counting happens only when the
  /// quota is enforced; in an unconfigured build this method behaves
  /// exactly as it always has.
  Future<void> saveCurrentItem({ListingStatus? status}) async {
    final item = _currentItem;
    if (item == null) return;
    final withPhotos =
        item.copyWith(extraPhotoPaths: List<String>.from(_extraPhotoPaths));
    final toSave = status == null
        ? withPhotos
        : withPhotos.copyWith(
            status: status,
            platforms: selectedPlatforms.toList(),
          );
    final index = _items.indexWhere((e) => e.id == toSave.id);
    final isFinalization = index < 0;
    if (index >= 0) {
      _items[index] = toSave;
    } else {
      _items.insert(0, toSave);
    }
    _currentItem = toSave;
    await _persist();
    if (isFinalization && freemiumQuotaEnforced) {
      await _quota.recordFinalization();
    }
    notifyListeners();
  }

  /// Opens an existing library item for editing / re-posting.
  void openItem(Item item) {
    _partialNotice = null;
    _photoMismatchWarning = null;
    // Saved items do not persist the session-scoped property report.
    final svc = _aiService;
    if (svc is RealEstateAiService) svc.clearReport();
    _currentItem = item;
    // Restore extra photos; bytes lazy-load from disk on demand.
    _extraPhotoPaths
      ..clear()
      ..addAll(item.extraPhotoPaths);
    _extraPhotoBytes
      ..clear()
      ..addAll(List<Uint8List?>.filled(item.extraPhotoPaths.length, null));
    _currentPhotoBytes = null;
    selectedPlatforms
      ..clear()
      ..addAll(item.platforms.isEmpty
          ? [Marketplace.facebook.name, Marketplace.ebay.name]
          : item.platforms);
    notifyListeners();
  }

  void discardCurrentItem() {
    _currentItem = null;
    _currentPhotoBytes = null;
    _extraPhotoBytes.clear();
    _extraPhotoPaths.clear();
    _partialNotice = null;
    _photoMismatchWarning = null;
    final svc = _aiService;
    if (svc is RealEstateAiService) svc.clearReport();
    notifyListeners();
  }

  Future<void> deleteItem(String id) async {
    _items.removeWhere((e) => e.id == id);
    if (_currentItem?.id == id) _currentItem = null;
    await _persist();
    notifyListeners();
  }

  Future<void> markSold(String id) async {
    final index = _items.indexWhere((e) => e.id == id);
    if (index < 0) return;
    _items[index] = _items[index].copyWith(status: ListingStatus.sold);
    await _persist();
    notifyListeners();
  }
}
