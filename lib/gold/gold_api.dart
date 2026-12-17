// Llamadas del juego Gold (jugador y administrador).
import 'dart:convert';

import 'package:flutter/services.dart';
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

/// Solo los dígitos de lo escrito: "$ 5.000" → 5000.
int? goldParseMoney(String text) =>
    int.tryParse(text.replaceAll(RegExp(r'\D'), ''));

/// Pone los puntos de miles mientras se escribe: 5000 → 5.000.
class GoldMoneyFormatter extends TextInputFormatter {
  static const _maxDigits = 12;

  static String format(num value) => goldMoney(value).substring(1);

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final raw = newValue.text.replaceAll(RegExp(r'\D'), '');
    if (raw.isEmpty) return const TextEditingValue();
    if (raw.length > _maxDigits) return oldValue;
    final text = format(int.parse(raw));
    // El cursor queda después de los mismos dígitos que tenía a la izquierda
    final cursor = newValue.selection.end.clamp(0, newValue.text.length);
    var digits = newValue.text
        .substring(0, cursor)
        .replaceAll(RegExp(r'\D'), '')
        .length;
    var position = 0;
    while (position < text.length && digits > 0) {
      if (text[position] != '.') digits--;
      position++;
    }
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: position),
    );
  }
}

String goldNumber(num n) => n.toInt().toString().padLeft(2, '0');

String goldNumbers(List<dynamic> numbers) =>
    numbers.map((n) => goldNumber(n as num)).join(' · ');

const goldPlaces = ['1.er premio', '2.º premio', '3.er premio'];

List<int> _ints(dynamic list, dynamic single) {
  if (list is List && list.isNotEmpty) {
    return [for (final v in list) (v as num).toInt()];
  }
  return single is num ? [single.toInt()] : const [];
}

/// Premios en orden. Los juegos cerrados antes tienen uno solo.
List<int> goldPrizes(Map<String, dynamic> g) => _ints(g['prizes'], g['prize']);

List<int> goldWinning(Map<String, dynamic> g) =>
    _ints(g['winning_numbers'], g['winning_number']);

/// "1.º 25 · 2.º 40 · 3.º 07"
String goldWinningText(Map<String, dynamic> g) {
  final numbers = goldWinning(g);
  if (numbers.length == 1) return goldNumber(numbers.first);
  return [
    for (var i = 0; i < numbers.length; i++)
      '${i + 1}.º ${goldNumber(numbers[i])}',
  ].join(' · ');
}

/// Una línea por premio ganado y el total cuando son varios.
List<String> goldHitLines(Map<String, dynamic> t) {
  final hits = t['hits'] as List? ?? const [];
  final single = goldWinning(t).length < 2;
  return [
    for (final h in hits)
      '${single ? 'Premio' : goldPlaces[(h['place'] as int) - 1]} con el '
          '${goldNumber(h['number'] as num)}'
          '${h['prize'] == null ? '' : ': ${goldMoney(h['prize'] as num)}'}',
    if (hits.length > 1) 'Total: ${goldMoney(t['won_total'] as num)}',
  ];
}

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

  /// Para otros módulos del administrador que usan el mismo manejo de errores.
  Future<Map<String, dynamic>> request(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) => _send(method, path, body);

  static Map<String, dynamic> _map(dynamic v) =>
      Map<String, dynamic>.from(v as Map);

  static List<Map<String, dynamic>> _list(dynamic v) => [
    for (final item in v as List) _map(item),
  ];

  // Jugador
  Future<Map<String, dynamic>> state() async =>
      _map((await _send('GET', '/gold/state'))['data']);

  Future<void> reserve(
    List<int> numbers,
    int total,
    List<int> prizes, {
    bool useBalance = false,
  }) => _send('POST', '/gold/reserve', {
    'numbers': numbers,
    'total': total,
    'prize': prizes.first,
    'prizes': prizes,
    if (useBalance) 'use_balance': true,
  });

  // Administrador
  Future<Map<String, dynamic>?> settings() async {
    final data = (await _send('GET', '/admin/gold/settings'))['data'];
    return data == null ? null : _map(data);
  }

  Future<void> saveSettings(Map<String, dynamic> values) =>
      _send('PUT', '/admin/gold/settings', values);

  Future<List<Map<String, dynamic>>> games() async =>
      _list((await _send('GET', '/admin/gold/games'))['items']);

  /// Reservas vigentes para la lista general de Jugadores.
  Future<List<Map<String, dynamic>>> participations(String state) async =>
      _list(
        (await _send(
          'GET',
          '/admin/gold/participations?state=$state',
        ))['items'],
      );

  Future<List<Map<String, dynamic>>> tickets(int gameId) async =>
      _list((await _send('GET', '/admin/gold/games/$gameId/tickets'))['items']);

  /// Devuelve la reserva revisada; "referral" informa la comisión, si la hubo.
  Future<Map<String, dynamic>> review(
    int ticketId, {
    required bool approve,
  }) async {
    final data = (await _send(
      'POST',
      '/admin/gold/tickets/$ticketId/${approve ? 'approve' : 'reject'}',
    ))['data'];
    return data == null ? <String, dynamic>{} : _map(data);
  }

  Future<void> schedule(int gameId, Map<String, dynamic> values) =>
      _send('PUT', '/admin/gold/games/$gameId/schedule', values);

  Future<Map<String, dynamic>> setWinners(
    int gameId,
    List<int> numbers,
  ) async => _map(
    (await _send('POST', '/admin/gold/games/$gameId/winner', {
      'winning_numbers': numbers,
    }))['data'],
  );

  Future<List<Map<String, dynamic>>> lotteries() async =>
      _list((await _send('GET', '/admin/games/lotteries'))['items']);
}
