// Clientes sin registrar: llamadas que el servidor solo acepta a un administrador.
import 'package:base_app/gold/gold_api.dart';

class GuestApi {
  final GoldApi _api;
  GuestApi([GoldApi? api]) : _api = api ?? GoldApi();

  Future<List<Map<String, dynamic>>> guests() async => [
    for (final g
        in (await _api.request('GET', '/admin/guests'))['data'] as List)
      Map<String, dynamic>.from(g as Map),
  ];

  Future<List<int>> suggest(int digits) async => [
    for (final n
        in (await _api.request(
              'GET',
              '/admin/guests/numbers?digits=$digits',
            ))['data']
            as List)
      (n as num).toInt(),
  ];

  Future<void> reserveDigits(
    Map<String, String> client,
    int digits,
    List<int> numbers,
  ) => _api.request('POST', '/admin/guests/reserve', {
    ...client,
    'digits': digits,
    'numbers': numbers,
  });

  Future<Map<String, dynamic>> goldState() => _api.state();

  Future<void> reserveGold(
    Map<String, String> client,
    List<int> numbers, {
    required bool paid,
    required int total,
    required List<int> prizes,
  }) => _api.request('POST', '/admin/guests/reserve', {
    ...client,
    'gold': true,
    'numbers': numbers,
    'paid': paid,
    'total': total,
    'prizes': prizes,
  });

  Future<void> update(int guestId, Map<String, String> client) =>
      _api.request('PATCH', '/admin/guests/$guestId', client);

  Future<void> link(int guestId, int userId) =>
      _api.request('POST', '/admin/guests/$guestId/link', {'user_id': userId});
}
