import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';

import 'package:snap2sell/app_theme.dart';
import 'package:snap2sell/models/item.dart';
import 'package:snap2sell/providers/app_state.dart';
import 'package:snap2sell/screens/profile_screen.dart';
import 'package:snap2sell/screens/sell_hub_screen.dart';
import 'package:snap2sell/services/storage_service.dart';

class _FakeStorage implements StorageService {
  _FakeStorage(this._items);

  final List<Item> _items;

  @override
  Future<List<Item>> loadItems() async => List<Item>.of(_items);

  @override
  Future<void> saveItems(List<Item> items) async {}
}

Item _item() => Item(
      id: 'itm_7',
      photoPath: '/tmp/no-such-photo.jpg',
      title: 'IKEA LACK Side Table — White',
      category: 'Furniture',
      condition: ItemCondition.good,
      priceLow: 8,
      priceHigh: 18,
      suggestedPrice: 12,
      description: 'Sturdy little table. Pickup in Chilliwack.',
    );

Widget _app(AppState state, Widget screen) {
  return ChangeNotifierProvider<AppState>.value(
    value: state,
    child: MaterialApp(theme: buildSnapTheme(), home: screen),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Marketplace handoff guidance', () {
    var clipboardWrites = <Object?>[];
    var launchCalls = 0;

    setUp(() {
      clipboardWrites = <Object?>[];
      launchCalls = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardWrites.add(call.arguments);
        }
        return null;
      });
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        (call) async {
          if (call.method == 'launch') launchCalls++;
          return true;
        },
      );
    });

    tearDown(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        null,
      );
    });

    Future<void> pumpHub(WidgetTester tester) async {
      final item = _item();
      final state = AppState(storage: _FakeStorage([item]))..init();
      state.openItem(item);
      await tester.pumpWidget(_app(state, const SellHubScreen()));
      await tester.pump();
    }

    testWidgets(
        'guidance sheet shows title and three steps before the handoff fires',
        (tester) async {
      await pumpHub(tester);

      await tester.ensureVisible(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();

      // The guidance sheet is up, naming the active listing explicitly.
      expect(find.text('Posting to Facebook Marketplace'), findsOneWidget);
      expect(
        find.text('You are posting: IKEA LACK Side Table — White'),
        findsOneWidget,
      );
      expect(find.text('Your full listing text is copied.'), findsOneWidget);
      expect(
        find.textContaining('tap the title field, long-press, and tap Paste'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Add your photo with the share button'),
        findsOneWidget,
      );
      expect(find.text('Open Marketplace'), findsOneWidget);

      // Nothing has been handed off yet: no clipboard write, no launch.
      expect(clipboardWrites, isEmpty);
      expect(launchCalls, 0);
    });

    testWidgets('dismissing the guidance cancels the handoff', (tester) async {
      await pumpHub(tester);

      await tester.ensureVisible(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();
      expect(find.text('Open Marketplace'), findsOneWidget);

      // Tap the barrier to dismiss without continuing.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      expect(find.text('Open Marketplace'), findsNothing);
      expect(clipboardWrites, isEmpty);
      expect(launchCalls, 0);
    });

    testWidgets('Open Marketplace runs the existing handoff', (tester) async {
      await pumpHub(tester);

      await tester.ensureVisible(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('List on Facebook Marketplace'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Open Marketplace'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open Marketplace'));
      // The handoff touches the real filesystem (File.exists on the
      // photo paths), which fake-async pumps never let finish — drive
      // this step in real time, then pump the result back in.
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(seconds: 1));
      });
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));

      // Clipboard got the standard packaged listing text, unchanged.
      expect(clipboardWrites, hasLength(1));
      final args = clipboardWrites.single as Map;
      expect(
        args['text'],
        'IKEA LACK Side Table — White\n'
        'Price: \$12\n'
        'Condition: Good\n'
        '\n'
        'Sturdy little table. Pickup in Chilliwack.',
      );
      // And the Marketplace create flow was opened.
      expect(launchCalls, 1);
    });
  });

  group('Profile footer version', () {
    testWidgets('footer renders the runtime package version', (tester) async {
      PackageInfo.setMockInitialValues(
        appName: 'Snap2Sell',
        packageName: 'ca.zoomindustries.snap2sell',
        version: '0.1.1',
        buildNumber: '3',
        buildSignature: '',
      );
      final state = AppState(storage: _FakeStorage(const []))..init();
      await tester.pumpWidget(_app(state, const ProfileScreen()));
      await tester.pump();
      // Let the version future resolve and the FutureBuilder rebuild.
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();

      expect(
        find.text('Snap2Sell v0.1.1 • Snap it. Sell it. Done.'),
        findsOneWidget,
      );
      expect(
        find.text('Snap2Sell v0.1.0 • Snap it. Sell it. Done.'),
        findsNothing,
      );
    });
  });
}
