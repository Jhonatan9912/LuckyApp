// Reporte PDF de juegos: selector (todos o uno) y descarga desde el servidor.
// Lo usan el panel web y el tablero admin de la app.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:base_app/data/api/api_service.dart';
import 'package:base_app/data/session/session_manager.dart';

class ActiveGame {
  final int id;
  final String label;
  const ActiveGame(this.id, this.label);
}

class ReportFile {
  final String name;
  final Uint8List bytes;
  const ReportFile(this.name, this.bytes);
}

Future<http.Response> _get(String path) async {
  final token = await SessionManager().getToken();
  return http
      .get(
        Uri.parse('${ApiService.defaultBaseUrl}/api/admin/games/report/$path'),
        headers: {'Authorization': 'Bearer $token'},
      )
      .timeout(const Duration(seconds: 60));
}

String _errorOf(http.Response r) {
  try {
    final body = json.decode(utf8.decode(r.bodyBytes));
    return (body['error'] ?? body['message'] ?? 'Error ${r.statusCode}')
        .toString();
  } catch (_) {
    return 'El servidor respondió ${r.statusCode}';
  }
}

Future<List<ActiveGame>> fetchActiveGames() async {
  final r = await _get('active');
  if (r.statusCode != 200) throw Exception(_errorOf(r));
  final items = (json.decode(utf8.decode(r.bodyBytes))['items'] as List);
  return [
    for (final g in items)
      ActiveGame(
        (g['id'] as num).toInt(),
        [
          'Juego #${g['id']}',
          g['digits'] == 5 ? 'Quinta' : '${g['digits']} cifras',
          '${g['players']} ${g['players'] == 1 ? 'jugador' : 'jugadores'}',
          if ((g['date'] ?? '').toString().isNotEmpty) '${g['date']}',
        ].join(' · '),
      ),
  ];
}

/// [gameId] nulo descarga todos los juegos activos en un solo PDF.
Future<ReportFile> fetchGamesReport(int? gameId) async {
  final r = await _get(gameId == null ? 'pdf' : 'pdf?game_id=$gameId');
  if (r.statusCode != 200) throw Exception(_errorOf(r));
  return ReportFile(
    gameId == null
        ? 'Revision-juegos-activos.pdf'
        : 'Revision-juego-$gameId.pdf',
    r.bodyBytes,
  );
}

/// Devuelve 0 para "todos", el id de un juego, o null si se cancela.
Future<int?> pickReportGame(BuildContext context, List<ActiveGame> games) {
  return showDialog<int>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Reporte en PDF'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('¿Qué reporte quieres descargar?'),
              const SizedBox(height: 12),
              ListTile(
                leading: const Icon(Icons.library_books_outlined),
                title: const Text('Todos los juegos activos'),
                subtitle: Text('${games.length} en un solo PDF'),
                onTap: () => Navigator.of(ctx).pop(0),
              ),
              const Divider(),
              const Text('O selecciona un juego:'),
              for (final g in games)
                ListTile(
                  leading: const Icon(Icons.picture_as_pdf_outlined),
                  title: Text(g.label),
                  onTap: () => Navigator.of(ctx).pop(g.id),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Cancelar'),
        ),
      ],
    ),
  );
}
