// Freemium listing quota tests.
//
// The quota mirrors store billing's config gating exactly: with no
// product ids configured it is completely inert (no counting, no gate,
// no UI state); configured, a free user may finalize
// FreemiumQuota.freeListingsPerMonth listing(s) per calendar month,
// and starting a new listing at the cap routes to the Premium screen
// unless a VERIFIED entitlement lifts the gate. Everything runs
// against fakes — no real store calls, ever.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:snap2sell/app_theme.dart';
import 'package:snap2sell/models/ai_analysis_result.dart';
import 'package:snap2sell/models/item.dart';
import 'package:snap2sell/providers/app_state.dart';
import 'package:snap2sell/screens/home_screen.dart';
import 'package:snap2sell/screens/premium_screen.dart';
import 'package:snap2sell/screens/processing_screen.dart';
import 'package:snap2sell/services/ai_service.dart';
import 'package:snap2sell/services/billing_config.dart';
import 'package:snap2sell/services/billing_service.dart';
import 'package:snap2sell/services/freemium_quota.dart';
import 'package:snap2sell/services/storage_service.dart';
import 'package:snap2sell/widgets/capture_helpers.dart';

import 'backend_ai_service_test.dart' show makeTestJpeg;

class _FakeBillingGateway implements BillingStoreGateway {
  final StreamController<List<StorePurchase>> _controller =
      StreamController<List<StorePurchase>>.broadcast();

  @override
  Future<bool> isAvailable() async => true;

  @override
  Stream<List<StorePurchase>> get purchaseUpdates => _controller.stream;

  @override
  Future<StoreProductCatalog> queryProducts(
    List<BillingProductConfig> configs,
  ) async =>
      StoreProductCatalog(
        products: [
          for (final c in configs)
            StoreProduct(
              id: c.id,
              kind: c.kind,
              title: 'Store title for ${c.id}',
              description: 'Store description for ${c.id}',
              price: '\$1.00',
              currencyCode: 'USD',
            ),
        ],
        notFoundIds: const [],
      );

  @override
  Future<bool> buy(StoreProduct product) async => true;

  @override
  Future<void> restorePurchases() async {}

  @override
  Future<void> completePurchase(StorePurchase purchase) async {}

  void emit(List<StorePurchase> purchases) => _controller.add(purchases);
}

class _VerifyingVerifier implements PurchaseVerifier {
  @override
  Future<PurchaseVerification> verify(StorePurchase purchase) async =>
      const PurchaseVerification.verified();
}

class _FakeStorage implements StorageService {
  _FakeStorage([List<Item>? seed]) : items = List<Item>.of(seed ?? const []);

  List<Item> items;

  @override
  Future<List<Item>> loadItems() async => List<Item>.of(items);

  @override
  Future<void> saveItems(List<Item> newItems) async {
    items = List<Item>.of(newItems);
  }
}

class _FixedAiService implements AiService {
  @override
  Future<AiAnalysisResult> analyzeItem(Uint8List photoBytes) async =>
      const AiAnalysisResult(
        title: 'Wooden Chair',
        category: 'Furniture',
        condition: ItemCondition.good,
        priceLow: 20,
        priceHigh: 45,
        suggestedPrice: 30,
        description: 'A sturdy wooden chair.',
      );

  @override
  Future<AiAnalysisResult> analyzeItems(List<Uint8List> photos) =>
      analyzeItem(photos.first);
}

const _monthlyConfig = BillingProductConfig(
  id: 'premium_monthly',
  kind: BillingProductKind.subscription,
);

BillingService _configuredBilling(
  _FakeBillingGateway gateway, {
  PurchaseVerifier verifier = const UnverifiedPurchaseVerifier(),
}) =>
    BillingService(
      products: const [_monthlyConfig],
      gateway: gateway,
      verifier: verifier,
    );

BillingService _unconfiguredBilling(_FakeBillingGateway gateway) =>
    BillingService(products: const [], gateway: gateway);

/// Builds an AppState wired to fakes and runs init(). The clock pins
/// "today" so month semantics are deterministic.
Future<AppState> _state({
  required BillingService billing,
  _FakeStorage? storage,
  DateTime Function()? now,
  FreemiumQuota? quota,
}) async {
  final state = AppState(
    storage: storage ?? _FakeStorage(),
    aiService: _FixedAiService(),
    billing: billing,
    freemiumQuota: quota ?? FreemiumQuota(now: now),
  );
  await state.init();
  return state;
}

/// Runs the analysis for a fresh item and finalizes it (the first
/// save that lands the draft on the dashboard).
Future<void> _finalizeOne(AppState state) async {
  await state.analyzePhotoBytes(makeTestJpeg(), savedPath: '/tmp/q.jpg');
  await state.saveCurrentItem();
}

/// Finalizes a full month's free allowance (the at-cap setup).
Future<void> _finalizeAllowance(AppState state) async {
  for (var i = 0; i < FreemiumQuota.freeListingsPerMonth; i++) {
    await _finalizeOne(state);
  }
}

/// Loads the real Roboto / Material Icons fonts (same approach as the
/// golden harness): the default test font is far bulkier, which makes
/// fixed-height screens like Processing overflow in widget tests.
Future<void> _loadFonts() async {
  Future<void> loadFamily(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final path in paths) {
      final file = File(path);
      if (!file.existsSync()) continue;
      final bytes = await file.readAsBytes();
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      added = true;
    }
    if (added) await loader.load();
  }

  final roots = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      Platform.environment['FLUTTER_ROOT']!,
    '/home/hatch/flutter',
  ];
  for (final root in roots) {
    final dir = '$root/bin/cache/artifacts/material_fonts';
    if (!Directory(dir).existsSync()) continue;
    await loadFamily('MaterialIcons', ['$dir/MaterialIcons-Regular.otf']);
    await loadFamily('Roboto', [
      for (final weight in ['Regular', 'Medium', 'Bold', 'Black'])
        '$dir/Roboto-$weight.ttf',
    ]);
    return;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(_loadFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('FreemiumQuota alone', () {
    test('the allowance constant is the single source of the number', () {
      expect(FreemiumQuota.freeListingsPerMonth, 2);
    });

    test('a fresh record has the full allowance available', () async {
      final quota = FreemiumQuota(now: () => DateTime(2026, 12, 3));
      await quota.load();
      expect(quota.usedThisMonth, 0);
      expect(quota.remaining, FreemiumQuota.freeListingsPerMonth);
      expect(quota.hasFreeListingLeft, isTrue);
    });

    test('recording a finalization consumes the monthly allowance',
        () async {
      final quota = FreemiumQuota(now: () => DateTime(2026, 12, 3));
      await quota.load();
      await quota.recordFinalization();
      expect(quota.usedThisMonth, 1);
      expect(quota.remaining, 1);
      expect(quota.hasFreeListingLeft, isTrue);
      await quota.recordFinalization();
      expect(quota.usedThisMonth, 2);
      expect(quota.remaining, 0);
      expect(quota.hasFreeListingLeft, isFalse);
    });

    test('a count stored in a past month reads as allowance available',
        () async {
      final november = FreemiumQuota(now: () => DateTime(2026, 11, 20));
      await november.load();
      await november.recordFinalization();
      await november.recordFinalization();
      expect(november.hasFreeListingLeft, isFalse);

      // Same device record, next month: the reset has already happened
      // on read — no write was needed to make the allowance available.
      final december = FreemiumQuota(now: () => DateTime(2026, 12, 1));
      await december.load();
      expect(december.usedThisMonth, 0);
      expect(december.remaining, FreemiumQuota.freeListingsPerMonth);
      expect(december.hasFreeListingLeft, isTrue);
    });

    test('the first finalization of a new month writes the new month',
        () async {
      final november = FreemiumQuota(now: () => DateTime(2026, 11, 20));
      await november.load();
      await november.recordFinalization();

      final december = FreemiumQuota(now: () => DateTime(2026, 12, 1));
      await december.load();
      await december.recordFinalization();
      expect(december.usedThisMonth, 1);

      // A later December read sees the December count, not November's.
      final decemberAgain =
          FreemiumQuota(now: () => DateTime(2026, 12, 25));
      await decemberAgain.load();
      expect(decemberAgain.usedThisMonth, 1);
      expect(decemberAgain.hasFreeListingLeft, isTrue);
    });
  });

  group('(a) not configured: the quota is completely inert', () {
    test('gate never fires, even with the allowance fully used', () async {
      final quota = FreemiumQuota(now: () => DateTime(2026, 12, 3));
      await quota.load();
      await quota.recordFinalization();
      await quota.recordFinalization();
      expect(quota.hasFreeListingLeft, isFalse);

      final state = await _state(
        billing: _unconfiguredBilling(_FakeBillingGateway()),
        quota: quota,
      );
      expect(state.freemiumQuotaEnforced, isFalse);
      expect(state.canStartNewListing, isTrue);
      // Nothing to show in the UI either.
      expect(state.freeListingsRemaining, isNull);
    });

    test('finalizing listings changes nothing and counts nothing',
        () async {
      final state = await _state(
        billing: _unconfiguredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeOne(state);
      expect(state.items, hasLength(1));
      expect(state.freeListingsUsedThisMonth, 0);
      expect(state.canStartNewListing, isTrue);
      expect(state.freeListingsRemaining, isNull);
    });
  });

  group('(b) configured, under the cap', () {
    test('creation proceeds and the count moves exactly at finalization',
        () async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      expect(state.freemiumQuotaEnforced, isTrue);
      expect(state.freeListingsRemaining, 2);
      expect(state.canStartNewListing, isTrue);

      // Analysis alone is not a listing: no count yet.
      await state.analyzePhotoBytes(makeTestJpeg(), savedPath: '/tmp/q.jpg');
      expect(state.freeListingsUsedThisMonth, 0);
      expect(state.freeListingsRemaining, 2);

      // Finalization (first save to the dashboard) counts, once.
      await state.saveCurrentItem();
      expect(state.freeListingsUsedThisMonth, 1);
      expect(state.freeListingsRemaining, 1);

      // Later saves of the same draft (the Price & Platforms save) are
      // updates — they never count again.
      await state.saveCurrentItem(status: ListingStatus.ready);
      expect(state.freeListingsUsedThisMonth, 1);
    });
  });

  group('(c) configured, at the cap, no verified entitlement', () {
    test('new listings are gated; existing drafts stay fully usable',
        () async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeAllowance(state);
      expect(state.canStartNewListing, isFalse);
      expect(state.freeListingsRemaining, 0);

      // The free drafts still open, edit, and save.
      final draft = state.items.first;
      state.openItem(draft);
      expect(state.currentItem?.id, draft.id);
      state.updateCurrentItem(title: 'Edited chair');
      await state.saveCurrentItem();
      expect(state.items.first.title, 'Edited chair');
      expect(state.freeListingsUsedThisMonth, 2);
    });

    testWidgets('starting a new listing routes to the Premium screen',
        (tester) async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await tester.runAsync(() => _finalizeAllowance(state));

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: buildSnapTheme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () =>
                        startCaptureFlow(context, ImageSource.camera),
                    child: const Text('New listing'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('New listing'));
      await tester.pumpAndSettle();

      expect(find.byType(PremiumScreen), findsOneWidget);
      expect(find.byType(ProcessingScreen), findsNothing);
    });

    testWidgets('the capture sheet is gated the same way', (tester) async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await tester.runAsync(() => _finalizeAllowance(state));

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: buildSnapTheme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showCaptureSheet(context),
                    child: const Text('Snap'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Snap'));
      await tester.pumpAndSettle();

      expect(find.byType(PremiumScreen), findsOneWidget);
      // The Camera/Gallery picker sheet never opened.
      expect(find.text('Take a Photo'), findsNothing);
    });
  });

  group('(d) verified entitlement lifts the gate', () {
    test('a verified purchase lifts the gate at the cap', () async {
      final gateway = _FakeBillingGateway();
      final state = await _state(
        billing: _configuredBilling(gateway, verifier: _VerifyingVerifier()),
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeAllowance(state);
      expect(state.canStartNewListing, isFalse);

      gateway.emit(const [
        StorePurchase(
          productId: 'premium_monthly',
          status: StorePurchaseStatus.purchased,
          purchaseId: 'order-1',
          verificationData: 'store-token',
        ),
      ]);
      await pumpEventQueue();

      expect(state.billing.hasVerifiedEntitlement, isTrue);
      expect(state.canStartNewListing, isTrue);
      // A verified holder sees no remaining-count line (unlimited).
      expect(state.freeListingsRemaining, isNull);
    });

    test('client-side ownership alone NEVER lifts the gate', () async {
      final gateway = _FakeBillingGateway();
      final state = await _state(
        // Default placeholder verifier: verifies nothing, by design.
        billing: _configuredBilling(gateway),
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeAllowance(state);

      gateway.emit(const [
        StorePurchase(
          productId: 'premium_monthly',
          status: StorePurchaseStatus.purchased,
          purchaseId: 'order-2',
          verificationData: 'store-token',
        ),
      ]);
      await pumpEventQueue();

      expect(state.hasPremiumEntitlement, isTrue); // owned on device
      expect(state.billing.hasVerifiedEntitlement, isFalse); // unverified
      expect(state.canStartNewListing, isFalse); // gate holds
    });

    testWidgets('under the cap, starting a listing enters the analysis '
        'flow, not Premium', (tester) async {
      // Phone-size surface: the Processing screen's column overflows
      // the default 800x600 test surface (the golden harness uses the
      // same phone size for the same reason).
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      // The image picker is stubbed with a picker that stays open
      // until the test closes it, so the flow can be observed sitting
      // in the analysis entry (Processing pushed) and then backing
      // out on cancel.
      final picker = Completer<Object?>();
      const channel = MethodChannel('plugins.flutter.io/image_picker');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) => picker.future);
      addTearDown(() => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));

      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      expect(state.canStartNewListing, isTrue);

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: buildSnapTheme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () =>
                        startCaptureFlow(context, ImageSource.gallery),
                    child: const Text('New listing'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('New listing'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // The analysis flow was entered; Premium was not routed to.
      expect(find.byType(ProcessingScreen), findsOneWidget);
      expect(find.byType(PremiumScreen), findsNothing);

      // Cancelling the picker backs the flow out cleanly.
      picker.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(ProcessingScreen), findsNothing);
      expect(find.byType(PremiumScreen), findsNothing);
    });
  });

  group('(e) deleting a draft does not refund the allowance', () {
    test('the count and the gate are unchanged after a delete', () async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeAllowance(state);
      expect(state.canStartNewListing, isFalse);

      await state.deleteItem(state.items.first.id);
      expect(state.items, hasLength(1));
      expect(state.freeListingsUsedThisMonth, 2);
      expect(state.freeListingsRemaining, 0);
      expect(state.canStartNewListing, isFalse);
    });
  });

  group('(f) persistence across restarts', () {
    test('the count survives a simulated restart', () async {
      final storage = _FakeStorage();
      final first = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        storage: storage,
        now: () => DateTime(2026, 12, 3),
      );
      await _finalizeOne(first);
      expect(first.freeListingsUsedThisMonth, 1);

      // A brand-new AppState (fresh quota object) over the same
      // device storage reads the persisted count back.
      final second = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        storage: storage,
        now: () => DateTime(2026, 12, 3),
      );
      expect(second.items, hasLength(1));
      expect(second.freeListingsUsedThisMonth, 1);
      expect(second.freeListingsRemaining, 1);
      expect(second.canStartNewListing, isTrue);
    });

    test('a restart in a new month restores the allowance', () async {
      final storage = _FakeStorage();
      final november = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        storage: storage,
        now: () => DateTime(2026, 11, 20),
      );
      await _finalizeAllowance(november);
      expect(november.canStartNewListing, isFalse);

      final december = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        storage: storage,
        now: () => DateTime(2026, 12, 1),
      );
      expect(december.freeListingsUsedThisMonth, 0);
      expect(december.freeListingsRemaining, 2);
      expect(december.canStartNewListing, isTrue);

      // And December's own finalization counts against December.
      await _finalizeOne(december);
      expect(december.freeListingsUsedThisMonth, 1);
      expect(december.canStartNewListing, isTrue);
    });
  });

  group('remaining-count line on the dashboard', () {
    Future<void> pumpHome(WidgetTester tester, AppState state) async {
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: buildSnapTheme(),
            home: const HomeScreen(),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('configured and under the cap: the count shows',
        (tester) async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await pumpHome(tester, state);
      expect(find.text('2 free listings left this month'), findsOneWidget);
    });

    testWidgets('configured and at the cap: the line says none left',
        (tester) async {
      final state = await _state(
        billing: _configuredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await tester.runAsync(() => _finalizeAllowance(state));
      await pumpHome(tester, state);
      expect(find.text('No free listings left this month'), findsOneWidget);
    });

    testWidgets('not configured: no quota line anywhere', (tester) async {
      final state = await _state(
        billing: _unconfiguredBilling(_FakeBillingGateway()),
        now: () => DateTime(2026, 12, 3),
      );
      await pumpHome(tester, state);
      expect(find.textContaining('free listing'), findsNothing);
    });
  });
}
