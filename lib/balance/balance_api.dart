// Usar el saldo de comisiones: llamadas del usuario y del administrador.
import 'package:base_app/gold/gold_api.dart';

class BalanceApi {
  final GoldApi _api;
  BalanceApi([GoldApi? api]) : _api = api ?? GoldApi();

  Future<Map<String, dynamic>> mine() async => Map<String, dynamic>.from(
    (await _api.request('GET', '/me/referrals/balance'))['data'] as Map,
  );

  Future<void> requestPlan(String productId) => _api.request(
    'POST',
    '/me/referrals/balance/plan',
    {'product_id': productId},
  );

  /// Comisión acumulada sin cobrar: {people: [...], totals: {...}}.
  Future<Map<String, dynamic>> clientBalances() async =>
      Map<String, dynamic>.from(
        (await _api.request('GET', '/admin/commission-balances'))['data']
            as Map,
      );

  Future<List<Map<String, dynamic>>> pending() async => [
    for (final r
        in (await _api.request('GET', '/admin/balance-requests'))['data']
            as List)
      Map<String, dynamic>.from(r as Map),
  ];

  Future<void> review(int id, {required bool approve}) => _api.request(
    'POST',
    '/admin/balance-requests/$id/${approve ? 'approve' : 'reject'}',
  );
}
