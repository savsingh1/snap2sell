// Purchase verification tests (paid upgrade, Phase 1).
//
// The verifier under test is BackendPurchaseVerifier, driven by a
// MockClient — no real network calls ever happen in tests. The
// contract that matters:
// (1) only a server "verified: true" answer lifts the entitlement
//     gate (BillingService.hasVerifiedEntitlement);
// (2) every failure shape — unverified answer, server error, network
//     failure, malformed body, missing token — leaves the gate down
//     while still recording the purchase as owned on the device.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import 'package:snap2sell/services/backend_purchase_verifier.dart';
import 'package:snap2sell/services/billing_config.dart';
import 'package:snap2sell/services/billing_service.dart';

class FakeBillingGateway implements BillingStoreGateway {
  int completeCalls = 0;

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
              price: '\$4.99',
              currencyCode: 'CAD',
            ),
        ],
        notFoundIds: const [],
      );

  @override
  Future<bool> buy(StoreProduct product) async => true;

  @override
  Future<void> restorePurchases() async {}

  @override
  Future<void> completePurchase(StorePurchase purchase) async {
    completeCalls++;
  }

  void emit(List<StorePurchase> purchases) => _controller.add(purchases);
}

BackendPurchaseVerifier verifierWith(
  http_testing.MockClientHandler handler,
) =>
    BackendPurchaseVerifier(
      verifyUrl: 'https://verify.example.test',
      appSecret: 'test-secret',
      client: http_testing.MockClient(handler),
    );

const monthly = BillingProductConfig(
  id: 'premium_monthly',
  kind: BillingProductKind.subscription,
);

const purchase = StorePurchase(
  productId: 'premium_monthly',
  status: StorePurchaseStatus.purchased,
  purchaseId: 'order-1',
  verificationData: 'play-token-abc',
  pendingComplete: true,
);

void main() {
  group('BackendPurchaseVerifier', () {
    test('posts productId, purchaseToken and the app secret, and maps '
        'a verified answer to verified', () async {
      late http.Request captured;
      final verifier = verifierWith((request) async {
        captured = request;
        return http.Response(jsonEncode({'verified': true}), 200);
      });

      final result = await verifier.verify(purchase);

      expect(result.isVerified, isTrue);
      expect(captured.url.toString(), 'https://verify.example.test/');
      expect(captured.headers['x-app-secret'], 'test-secret');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['productId'], 'premium_monthly');
      expect(body['purchaseToken'], 'play-token-abc');
    });

    test('a verified:false answer maps to unverified', () async {
      final verifier = verifierWith((_) async => http.Response(
            jsonEncode({'verified': false, 'state': 'SUBSCRIPTION_STATE_EXPIRED'}),
            200,
          ));
      final result = await verifier.verify(purchase);
      expect(result.isVerified, isFalse);
    });

    test('a server error maps to unverified, never verified', () async {
      final verifier = verifierWith((_) async => http.Response(
            jsonEncode({
              'error': {'category': 'AUTH_ERROR', 'message': 'nope'}
            }),
            500,
          ));
      final result = await verifier.verify(purchase);
      expect(result.isVerified, isFalse);
    });

    test('a malformed success body maps to unverified', () async {
      final verifier =
          verifierWith((_) async => http.Response('not json', 200));
      final result = await verifier.verify(purchase);
      expect(result.isVerified, isFalse);
    });

    test('a transport failure maps to unverified and does not throw',
        () async {
      final verifier = verifierWith(
        (_) async => throw http.ClientException('offline'),
      );
      final result = await verifier.verify(purchase);
      expect(result.isVerified, isFalse);
    });

    test('an empty purchase token is unverified without any HTTP call',
        () async {
      var calls = 0;
      final verifier = verifierWith((_) async {
        calls++;
        return http.Response(jsonEncode({'verified': true}), 200);
      });
      final result = await verifier.verify(const StorePurchase(
        productId: 'premium_monthly',
        status: StorePurchaseStatus.purchased,
        verificationData: '',
      ));
      expect(result.isVerified, isFalse);
      expect(calls, 0);
    });
  });

  group('BillingService with the backend verifier', () {
    late FakeBillingGateway gateway;

    setUp(() {
      gateway = FakeBillingGateway();
    });

    Future<BillingService> readyService(PurchaseVerifier verifier) async {
      final service = BillingService(
        products: const [monthly],
        gateway: gateway,
        verifier: verifier,
      );
      await service.initialise();
      expect(service.state, BillingServiceState.ready);
      return service;
    }

    test('a server-verified purchase lifts the entitlement gate',
        () async {
      final service = await readyService(verifierWith(
        (_) async => http.Response(jsonEncode({'verified': true}), 200),
      ));
      gateway.emit(const [purchase]);
      await pumpEventQueue();
      expect(service.isOwned('premium_monthly'), isTrue);
      expect(service.hasVerifiedEntitlement, isTrue);
      // Store bookkeeping still completes (acknowledgement != proof).
      expect(gateway.completeCalls, 1);
      service.dispose();
    });

    test('a server-unverified purchase records ownership but the gate '
        'stays down', () async {
      final service = await readyService(verifierWith(
        (_) async => http.Response(
          jsonEncode({'verified': false, 'state': 'SUBSCRIPTION_STATE_ON_HOLD'}),
          200,
        ),
      ));
      gateway.emit(const [purchase]);
      await pumpEventQueue();
      expect(service.isOwned('premium_monthly'), isTrue);
      expect(service.hasVerifiedEntitlement, isFalse);
      service.dispose();
    });

    test('a verification server failure keeps the gate down', () async {
      final service = await readyService(verifierWith(
        (_) async => http.Response('boom', 502),
      ));
      gateway.emit(const [purchase]);
      await pumpEventQueue();
      expect(service.isOwned('premium_monthly'), isTrue);
      expect(service.hasVerifiedEntitlement, isFalse);
      service.dispose();
    });

    test('a restored purchase verified by the server lifts the gate',
        () async {
      final service = await readyService(verifierWith(
        (_) async => http.Response(jsonEncode({'verified': true}), 200),
      ));
      gateway.emit(const [
        StorePurchase(
          productId: 'premium_monthly',
          status: StorePurchaseStatus.restored,
          purchaseId: 'order-0',
          verificationData: 'play-token-abc',
        ),
      ]);
      await pumpEventQueue();
      expect(service.isOwned('premium_monthly'), isTrue);
      expect(service.hasVerifiedEntitlement, isTrue);
      service.dispose();
    });
  });
}
