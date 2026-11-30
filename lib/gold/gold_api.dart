// Llamadas del juego Gold (jugador y administrador).
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'package:base_app/data/api/api_service.dart';
import 'package:base_app/data/session/session_manager.dart';

/// Error con un mensaje listo para mostrar; [code] permite reaccionar.
class GoldException implements Exception {
  final String message;
  final String code;
  const GoldException(this.message, [this.code = '']);

  @override
  String toString() => message;
}

String goldMoney(num value) {
  final digits = value.toInt().toString();
  final out = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write('.');
    out.write(digits[i]);
  }
  return '\$$out';
}

String goldNumber(num n) => n.toInt().toString().padLeft(2, '0');

String goldNumbers(List<dynamic> numbers) =>
    numbers.map((n) => goldNumber(n as num)).join(' · ');

/// "2026-11-30" + "21:00" → "30/11/2026 9:00 p. m."
String goldSchedule(Map<String, dynamic> g) {
  final lottery = (g['lottery'] ?? '').toString();
  final date = (g['date'] ?? '').toString().split('-');
  final time = (g['time'] ?? '').toString().split(':');
  if (lottery.isEmpty && date.length != 3) return 'Sorteo por programar';
  var when = date.length == 3 ? '${date[2]}/${date[1]}/${date[0]}' : '';
  if (time.length >= 2) {
    final hour = int.tryParse(time[0]) ?? 0;
    final h12 = hour % 12 == 0 ? 12 : hour % 12;
    when += ' $h12:${time[1]} ${hour < 12 ? 'a. m.' : 'p. m.'}';
  }
  return [lottery, when].where((v) => v.isNotEmpty).join(' · ');
}

class GoldApi {
  final http.Client _client;
  final Future<String?> Function() _token;
  final String? _baseUrl;

  GoldApi({
    http.Client? client,
    Future<String?> Function()? token,
    String? baseUrl,
  }) : _client = client ?? http.Client(),
       _token = token ?? (() => SessionManager().getToken()),
       _baseUrl = baseUrl;

  Future<Map<String, dynamic>> _send(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    http.Response response;
    try {
      final request =
          http.Request(
              method,
              Uri.parse('${_baseUrl ?? ApiService.defaultBaseUrl}/api$path'),
            )
            ..headers.addAll({
              'Authorization': 'Bearer ${await _token()}',
              'Content-Type': 'application/json',
            });
      if (body != null) request.body = json.encode(body);
      response = await http.Response.fromStream(
        await _client.send(request).timeout(const Duration(seconds: 20)),
      );
    } catch (_) {
      throw const GoldException(
        'No hay conexión con el servidor. Inténtalo de nuevo.',
        'NETWORK_ERROR',
      );
    }

    Map<String, dynamic> data = const {};
    try {
      data = json.decode(utf8.decode(response.bodyBytes));
    } catch (_) {}
    if (response.statusCode != 200) {
      throw GoldException(
        (data['message'] ?? data['error'] ?? 'Error ${response.statusCode}')
            .toString(),
        (data['code'] ?? '').toString(),
      );
    }
    return data;
  }

  static Map<String, dynamic> _map(dynamic v) =>
      Map<String, dynamic>.from(v as Map);

  static List<Map<String, dynamic>> _list(dynamic v) => [
    for (final item in v as List) _map(item),
  ];

  // Jugador
  Future<Map<String, dynamic>> state() async =>
      _map((await _send('GET', '/gold/state'))['data']);

  Future<void> reserve(List<int> numbers, int total, int prize) => _send(
    'POST',
    '/gold/reserve',
    {'numbers': numbers, 'total': total, 'prize': prize},
  );

  // Administrador
  Future<Map<String, dynamic>?> settings() async {
    final data = (await _send('GET', '/admin/gold/settings'))['data'];
    return data == null ? null : _map(data);
  }

  Future<void> saveSettings(Map<String, dynamic> values) =>
      _send('PUT', '/admin/gold/settings', values);

  Future<List<Map<String, dynamic>>> games() async =>
      _list((await _send('GET', '/admin/gold/games'))['items']);

  Future<List<Map<String, dynamic>>> tickets(int gameId) async => _list(
    (await _send('GET', '/admin/gold/games/$gameId/tickets'))['items'],
  );

  Future<void> review(int ticketId, {required bool approve}) => _send(
    'POST',
    '/admin/gold/tickets/$ticketId/${approve ? 'approve' : 'reject'}',
  );

  Future<void> schedule(int gameId, Map<String, dynamic> values) =>
      _send('PUT', '/admin/gold/games/$gameId/schedule', values);

  Future<Map<String, dynamic>> setWinner(int gameId, int number) async => _map(
    (await _send('POST', '/admin/gold/games/$gameId/winner', {
      'winning_number': number,
    }))['data'],
  );

  Future<List<Map<String, dynamic>>> lotteries() async =>
      _list((await _send('GET', '/admin/games/lotteries'))['items']);
}
