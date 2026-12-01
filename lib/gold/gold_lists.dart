// Gold dentro de las listas generales de Juegos y Jugadores del administrador.
// Los ids de Gold van en negativo: su numeración es aparte y no deben
// confundirse con los juegos de cifras.
import 'package:flutter/foundation.dart';

import 'gold_api.dart';

Future<List<Map<String, dynamic>>> goldGameMaps({
  String q = '',
  GoldApi? api,
}) async {
  try {
    final games = await (api ?? GoldApi()).games();
    return [
      for (final g in games)
        if (g['listed'] == true &&
            _matches(q, 'gold #${g['id']} ${g['lottery']}'))
          {
            'id': -(g['id'] as int),
            'lottery_name': g['lottery'] ?? '',
            'played_date': g['date'] ?? '',
            'played_time': g['time'] ?? '',
            'players_count': (g['pending'] as int) + (g['approved'] as int),
            'winning_number': g['winning_number'],
            'gold_result': g['closed'] == true ? goldWinningText(g) : null,
            'state_id': null,
            'digits': 0,
          },
    ];
  } catch (e) {
    // Un fallo de Gold no debe dejar sin lista a los demás juegos
    debugPrint('Gold no cargó en la lista de juegos: $e');
    return const [];
  }
}

Future<List<Map<String, dynamic>>> goldPlayerMaps({
  String q = '',
  String state = 'active',
  GoldApi? api,
}) async {
  try {
    final rows = await (api ?? GoldApi()).participations(state);
    return [
      for (final p in rows)
        if (_matches(
          q,
          '${p['player_name']} ${p['code']} ${p['lottery_name']}',
        ))
          {
            'user_id': p['user_id'],
            'player_name': p['player_name'],
            'code': p['code'],
            'game_id': -(p['game_id'] as int),
            'lottery_name': p['lottery_name'],
            'played_date': p['played_date'],
            'played_time': p['played_time'],
            'numbers': [
              for (final n in p['numbers'] as List) goldNumber(n as num),
            ],
            'digits': 0,
            'gold_status': p['status_label'],
          },
    ];
  } catch (e) {
    debugPrint('Gold no cargó en la lista de jugadores: $e');
    return const [];
  }
}

bool _matches(String q, String text) =>
    q.isEmpty || text.toLowerCase().contains(q.toLowerCase());
