// Accounts feature tests (accounts-v1).
//
// The service under test is AccountService, driven by a MockClient
// fake of the accounts Cloud Function plus an in-memory TokenStore —
// no real network, no platform secure storage. The contract that
// matters:
// (1) the feature is fully inert when ACCOUNTS_URL is not configured;
// (2) register/login store the session token only on a server ok;
// (3) a definitive server refusal at launch clears a dead token, a
//     network failure does not;
// (4) AppState exposes signed-in state and the Profile account
//     section renders its signed-out and signed-in shapes — and does
//     not exist at all in an unconfigured build.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:snap2sell/app_theme.dart';
import 'package:snap2sell/models/item.dart';
import 'package:snap2sell/providers/app_state.dart';
import 'package:snap2sell/screens/profile_screen.dart';
import 'package:snap2sell/services/account_service.dart';
import 'package:snap2sell/services/storage_service.dart';

class _MemoryTokenStore implements TokenStore {
  String? token;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async => token = value;

  @override
  Future<void> clear() async => token = null;
}

/// A token store whose every operation throws, standing in for a
/// platform secure-storage failure at launch (Keychain error, plugin
/// failure). The accounts system must absorb this completely.
class _ThrowingTokenStore implements TokenStore {
  @override
  Future<String?> read() async => throw StateError('keychain unavailable');

  @override
  Future<void> write(String token) async =>
      throw StateError('keychain unavailable');

  @override
  Future<void> clear() async => throw StateError('keychain unavailable');
}

/// An account service whose restore throws outright, standing in for
/// any unexpected failure inside the restore itself. AppState.init
/// must absorb this and still finish loading, signed out.
class _ThrowingRestoreService extends AccountService {
  _ThrowingRestoreService()
      : super(
          accountsUrl: 'https://accounts.example.test',
          appSecret: 'test-secret',
        );

  @override
  Future<String?> restoreSession() async =>
      throw StateError('restore exploded');
}

class _FakeStorage implements StorageService {
  @override
  Future<List<Item>> loadItems() async => <Item>[];

  @override
  Future<void> saveItems(List<Item> items) async {}
}

/// A minimal in-memory stand-in for the accounts Cloud Function,
/// honouring the same response contract as functions/accounts/.
class _FakeAccountsServer {
  final Map<String, String> _passwords = {}; // lowercase -> password
  final Map<String, String> _display = {}; // lowercase -> as registered

  String _tokenFor(String lower) => 'tok::$lower';

  Future<http.Response> call(http.Request request) async {
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    switch (body['action']) {
      case 'register':
        final username = body['username'] as String;
        final lower = username.toLowerCase();
        if (_passwords.containsKey(lower)) {
          return _json({'ok': false, 'error': 'username_taken'});
        }
        _passwords[lower] = body['password'] as String;
        _display[lower] = username;
        return _json({'ok': true, 'token': _tokenFor(lower)});
      case 'login':
        final lower = (body['username'] as String).toLowerCase();
        if (_passwords[lower] != body['password']) {
          return _json({'ok': false, 'error': 'invalid_credentials'});
        }
        return _json({'ok': true, 'token': _tokenFor(lower)});
      case 'me':
        final lower = _lowerFromToken(body['token']);
        if (lower == null || !_passwords.containsKey(lower)) {
          return _json({'ok': false});
        }
        return _json({'ok': true, 'username': _display[lower]});
      case 'delete':
        final lower = _lowerFromToken(body['token']);
        if (lower == null || _passwords[lower] != body['password']) {
          return _json({'ok': false, 'error': 'invalid_credentials'});
        }
        _passwords.remove(lower);
        _display.remove(lower);
        return _json({'ok': true});
      default:
        return _json({'ok': false, 'error': 'unknown'});
    }
  }

  String? _lowerFromToken(Object? token) {
    if (token is String && token.startsWith('tok::')) {
      return token.substring(5);
    }
    return null;
  }

  http.Response _json(Map<String, dynamic> body) =>
      http.Response(jsonEncode(body), 200);
}

AccountService _service(
  http_testing.MockClientHandler handler, {
  TokenStore? store,
  String accountsUrl = 'https://accounts.example.test',
}) =>
    AccountService(
      accountsUrl: accountsUrl,
      appSecret: 'test-secret',
      client: http_testing.MockClient(handler),
      tokenStore: store ?? _MemoryTokenStore(),
    );

void main() {
  group('AccountService', () {
    test('register posts the contract and stores the session token',
        () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      late http.Request captured;
      final service = _service((request) async {
        captured = request;
        return server.call(request);
      }, store: store);

      final result = await service.register(
        username: 'Alice',
        password: 'hunter2pass',
        email: 'alice@example.com',
      );

      expect(result.ok, isTrue);
      expect(result.username, 'Alice');
      expect(store.token, 'tok::alice');
      expect(captured.url.toString(), 'https://accounts.example.test/');
      expect(captured.headers['x-app-secret'], 'test-secret');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['action'], 'register');
      expect(body['username'], 'Alice');
      expect(body['password'], 'hunter2pass');
      expect(body['email'], 'alice@example.com');
    });

    test('register with a taken username fails and stores nothing',
        () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');

      final result =
          await service.register(username: 'ALICE', password: 'otherpass1');
      expect(result.ok, isFalse);
      expect(result.message, contains('already taken'));
      expect(store.token, 'tok::alice',
          reason: 'the first session is untouched');
    });

    test('login confirms the canonical username via me', () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');
      await service.signOut();
      expect(store.token, isNull);

      final result =
          await service.login(username: 'alice', password: 'hunter2pass');
      expect(result.ok, isTrue);
      expect(result.username, 'Alice');
      expect(store.token, 'tok::alice');
    });

    test('login with a wrong password fails as invalid credentials',
        () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');
      await service.signOut();

      final result =
          await service.login(username: 'Alice', password: 'wrongpass1');
      expect(result.ok, isFalse);
      expect(result.message, contains('incorrect'));
      expect(store.token, isNull);
    });

    test('restoreSession returns the username for a live token', () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore()..token = 'tok::alice';
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');

      expect(await service.restoreSession(), 'Alice');
      expect(store.token, 'tok::alice');
    });

    test('restoreSession clears a token the server refuses', () async {
      final store = _MemoryTokenStore()..token = 'tok::ghost';
      final service = _service(_FakeAccountsServer().call, store: store);

      expect(await service.restoreSession(), isNull);
      expect(store.token, isNull, reason: 'a dead token is cleared');
    });

    test('restoreSession keeps the token when the server is unreachable',
        () async {
      final store = _MemoryTokenStore()..token = 'tok::alice';
      final service = _service(
        (_) async => throw http.ClientException('offline'),
        store: store,
      );

      expect(await service.restoreSession(), isNull);
      expect(store.token, 'tok::alice',
          reason: 'a flaky connection must not sign the user out');
    });

    test('restoreSession returns null when the token store throws on read',
        () async {
      var calls = 0;
      final service = _service(
        (_) async {
          calls++;
          return http.Response('{}', 200);
        },
        store: _ThrowingTokenStore(),
      );

      expect(await service.restoreSession(), isNull);
      expect(calls, 0, reason: 'no token could be read, so no HTTP call');
    });

    test('restoreSession without a token makes no HTTP call', () async {
      var calls = 0;
      final service = _service((_) async {
        calls++;
        return http.Response('{}', 200);
      });
      expect(await service.restoreSession(), isNull);
      expect(calls, 0);
    });

    test('deleteAccount deletes on the server and clears the token',
        () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');

      final wrong = await service.deleteAccount(password: 'wrongpass1');
      expect(wrong.ok, isFalse);
      expect(store.token, 'tok::alice', reason: 'account survives');

      final result = await service.deleteAccount(password: 'hunter2pass');
      expect(result.ok, isTrue);
      expect(store.token, isNull);
      expect(await service.restoreSession(), isNull);
    });

    test('a transport failure fails closed and never throws', () async {
      final service = _service(
        (_) async => throw http.ClientException('offline'),
      );
      final result =
          await service.register(username: 'Alice', password: 'hunter2pass');
      expect(result.ok, isFalse);
      expect(result.message, contains('Could not reach'));
    });

    test('an unconfigured service refuses without any HTTP call', () async {
      var calls = 0;
      final service = _service(
        (_) async {
          calls++;
          return http.Response('{}', 200);
        },
        accountsUrl: '',
      );
      expect(service.isConfigured, isFalse);
      final result =
          await service.register(username: 'Alice', password: 'hunter2pass');
      expect(result.ok, isFalse);
      expect(await service.restoreSession(), isNull);
      expect(calls, 0);
    });
  });

  group('AppState accounts', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    Future<AppState> stateWith(AccountService service) async {
      final state = AppState(storage: _FakeStorage(), accountService: service);
      await state.init();
      return state;
    }

    test('init restores a live session', () async {
      final server = _FakeAccountsServer();
      final store = _MemoryTokenStore();
      final service = _service(server.call, store: store);
      await service.register(username: 'Alice', password: 'hunter2pass');

      final state = await stateWith(service);
      expect(state.accountsConfigured, isTrue);
      expect(state.isSignedIn, isTrue);
      expect(state.accountUsername, 'Alice');
    });

    test('sign in, sign out, and delete move the state', () async {
      final server = _FakeAccountsServer();
      final service = _service(server.call);
      final registrar = _service(server.call);
      await registrar.register(username: 'Alice', password: 'hunter2pass');
      await registrar.signOut();

      final state = await stateWith(service);
      expect(state.isSignedIn, isFalse);

      final bad = await state.signIn(username: 'Alice', password: 'nope1234');
      expect(bad.ok, isFalse);
      expect(state.isSignedIn, isFalse);

      final good =
          await state.signIn(username: 'Alice', password: 'hunter2pass');
      expect(good.ok, isTrue);
      expect(state.accountUsername, 'Alice');

      await state.signOutAccount();
      expect(state.isSignedIn, isFalse);

      await state.signIn(username: 'Alice', password: 'hunter2pass');
      final deleted = await state.deleteAccount(password: 'hunter2pass');
      expect(deleted.ok, isTrue);
      expect(state.isSignedIn, isFalse);
      expect(state.accountUsername, isNull);
    });

    test('init completes signed out when the token store throws on read',
        () async {
      final service = _service(
        _FakeAccountsServer().call,
        store: _ThrowingTokenStore(),
      );

      // Must not throw: a secure-storage failure at launch resolves
      // to a loaded, signed-out app state.
      final state = await stateWith(service);
      expect(state.isLoaded, isTrue);
      expect(state.accountsConfigured, isTrue);
      expect(state.isSignedIn, isFalse);
      expect(state.accountUsername, isNull);
    });

    test('init completes signed out when restore itself throws', () async {
      final state = await stateWith(_ThrowingRestoreService());
      expect(state.isLoaded, isTrue);
      expect(state.isSignedIn, isFalse);
      expect(state.accountUsername, isNull);
    });

    test('an unconfigured build reports no accounts and no session',
        () async {
      final state = await stateWith(_service(
        (_) async => http.Response('{}', 200),
        accountsUrl: '',
      ));
      expect(state.accountsConfigured, isFalse);
      expect(state.isSignedIn, isFalse);
    });
  });

  group('Profile account section', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'Snap2Sell',
        packageName: 'ca.zoomindustries.snap2sell',
        version: '0.1.1',
        buildNumber: '3',
        buildSignature: '',
      );
    });

    Widget app(AppState state) => ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: buildSnapTheme(),
            home: const ProfileScreen(),
          ),
        );

    Future<AppState> pumpedState(
      WidgetTester tester,
      AccountService service,
    ) async {
      tester.view.physicalSize = const Size(1080, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState(storage: _FakeStorage(), accountService: service);
      await state.init();
      await tester.pumpWidget(app(state));
      await tester.pump();
      return state;
    }

    testWidgets('signed out: Sign Up and Sign In are offered',
        (tester) async {
      final service = _service(_FakeAccountsServer().call);
      await pumpedState(tester, service);

      expect(find.text('Account'), findsOneWidget);
      expect(find.text('Sign Up'), findsOneWidget);
      expect(find.text('Sign In'), findsOneWidget);
      expect(find.text('Sign Out'), findsNothing);
    });

    testWidgets('signed in: username, Sign Out, and Delete Account show',
        (tester) async {
      final server = _FakeAccountsServer();
      final service = _service(server.call);
      await service.register(username: 'Alice', password: 'hunter2pass');
      await pumpedState(tester, service);

      expect(find.text('Signed in as Alice'), findsOneWidget);
      expect(find.text('Sign Out'), findsOneWidget);
      expect(find.text('Delete Account'), findsOneWidget);
      expect(find.text('Sign Up'), findsNothing);
    });

    testWidgets('unconfigured: no account section anywhere',
        (tester) async {
      final service = _service(
        (_) async => http.Response('{}', 200),
        accountsUrl: '',
      );
      await pumpedState(tester, service);

      expect(find.text('Account'), findsNothing);
      expect(find.text('Sign Up'), findsNothing);
      expect(find.text('Sign In'), findsNothing);
    });
  });
}
