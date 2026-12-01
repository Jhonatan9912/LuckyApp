// Reportes de juegos (Excel y PDF): selector de juegos activos o cerrados
// (uno o varios) y descarga desde el servidor.
// Lo usan el panel web y el tablero admin de la app.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:base_app/data/api/api_service.dart';
import 'package:base_app/data/session/session_manager.dart';
import 'package:base_app/gold/gold_api.dart' show goldWinningText;

enum ReportFormat {
  excel(
    'Reporte en Excel',
    'xlsx',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  ),
  pdf('Reporte en PDF', 'pdf', 'application/pdf');

  final String title;
  final String extension;
  final String mimeType;
  const ReportFormat(this.title, this.extension, this.mimeType);
}

enum ReportState {
  all('Todos', 'todos los juegos'),
  active('Activos', 'los juegos activos'),
  closed('Cerrados', 'los juegos cerrados');

  final String label;
  final String description;
  const ReportState(this.label, this.description);
}

class ReportGame {
  final int id;
  final bool closed;
  final String title;
  final String detail;
  final bool gold;
  const ReportGame({
    required this.id,
    required this.closed,
    required this.title,
    required this.detail,
    this.gold = false,
  });

  factory ReportGame.fromJson(Map<String, dynamic> g) {
    final digits = (g['digits'] as num).toInt();
    final players = (g['players'] as num).toInt();
    final closed = g['closed'] == true;
    final gold = g['mode'] == 'Gold';
    String winner = '';
    if (closed && gold) {
      winner = goldWinningText(g);
    } else if (closed) {
      final n = '${g['winning_number']}'.padLeft(digits, '0');
      winner = digits == 5 ? '${n.substring(0, 4)}-${n.substring(4)}' : n;
    }
    final schedule = [
      (g['lottery'] ?? '').toString(),
      (g['date'] ?? '').toString(),
    ].where((v) => v.isNotEmpty).join(' ');

    return ReportGame(
      id: (g['id'] as num).toInt(),
      closed: closed,
      gold: gold,
      title: gold
          ? 'Gold #${g['id']}'
          : 'Juego #${g['id']} · ${digits == 5 ? 'Quinta' : '$digits cifras'}',
      detail: [
        closed ? 'Cerrado, ganó el $winner' : '${g['status']}',
        '$players ${players == 1 ? 'jugador' : 'jugadores'}',
        if (schedule.isNotEmpty) schedule,
      ].join(' · '),
    );
  }

  bool matches(ReportState state, String query) =>
      (state == ReportState.all ||
          closed == (state == ReportState.closed)) &&
      (query.isEmpty ||
          '$title $detail'.toLowerCase().contains(query.toLowerCase()));
}

/// Un juego ([gameId], siempre completo) o todos los de un estado ([state]),
/// resumidos o con el detalle de cada uno ([full]).
class ReportChoice {
  final int? gameId;
  final ReportState state;
  final bool full;

  /// Un solo juego de Gold (su numeración es aparte).
  final bool gold;
  const ReportChoice.game(int this.gameId, {this.gold = false})
    : state = ReportState.all,
      full = true;
  const ReportChoice.many(this.state, {required this.full})
    : gameId = null,
      gold = false;
}

class ReportFile {
  final String name;
  final Uint8List bytes;
  final String mimeType;
  const ReportFile(this.name, this.bytes, this.mimeType);
}

Future<http.Response> _get(String path) async {
  final token = await SessionManager().getToken();
  return http
      .get(
        Uri.parse('${ApiService.defaultBaseUrl}/api/admin/$path'),
        headers: {'Authorization': 'Bearer $token'},
      )
      .timeout(const Duration(seconds: 90));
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

/// Todos los juegos con números reservados, del más nuevo al más antiguo.
Future<List<ReportGame>> fetchReportGames() async {
  final r = await _get('games/report/list?state=all&include_gold=1');
  if (r.statusCode != 200) throw Exception(_errorOf(r));
  final items = (json.decode(utf8.decode(r.bodyBytes))['items'] as List);
  return [
    for (final g in items) ReportGame.fromJson(g as Map<String, dynamic>),
  ];
}

Future<ReportFile> fetchReport(
  ReportFormat format,
  ReportChoice choice, {
  bool gold = false,
}) async {
  final onlyGold = gold || choice.gold;
  final query = choice.gameId != null
      ? 'game_id=${choice.gameId}'
      : 'state=${choice.state.name}'
            '&detail=${choice.full ? 'full' : 'summary'}'
            '${onlyGold ? '' : '&include_gold=1'}';
  final path = onlyGold
      ? 'gold/report/${format.name}'
      : format == ReportFormat.pdf
      ? 'games/report/pdf'
      : 'dashboard/export-active-games';
  final r = await _get('$path?$query');
  if (r.statusCode != 200) throw Exception(_errorOf(r));

  final what = choice.gameId != null
      ? 'juego-${choice.gameId}'
      : switch (choice.state) {
          ReportState.all => 'todos-los-juegos',
          ReportState.active => 'juegos-activos',
          ReportState.closed => 'juegos-cerrados',
        };
  final kind = choice.gameId != null
      ? ''
      : (choice.full ? '-completo' : '-resumido');
  return ReportFile(
    'Reporte-${onlyGold ? 'gold-' : ''}$what$kind.${format.extension}',
    r.bodyBytes,
    format.mimeType,
  );
}

/// Devuelve lo que se quiere descargar, o null si se cancela.
Future<ReportChoice?> pickReport(
  BuildContext context,
  ReportFormat format,
  List<ReportGame> games,
) {
  return showDialog<ReportChoice>(
    context: context,
    builder: (_) => _ReportPicker(format: format, games: games),
  );
}

class _ReportPicker extends StatefulWidget {
  final ReportFormat format;
  final List<ReportGame> games;
  const _ReportPicker({required this.format, required this.games});

  @override
  State<_ReportPicker> createState() => _ReportPickerState();
}

class _ReportPickerState extends State<_ReportPicker> {
  ReportState _state = ReportState.all;
  bool _full = false;
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final visible = [
      for (final g in widget.games)
        if (g.matches(_state, _query)) g,
    ];
    final total = widget.games.where((g) => g.matches(_state, '')).length;
    final icon = widget.format == ReportFormat.pdf
        ? Icons.picture_as_pdf_outlined
        : Icons.table_chart_outlined;
    final height = MediaQuery.sizeOf(context).height * 0.7;

    // Todo se desplaza junto: con el teclado abierto, letra grande o el celular
    // acostado, los controles fijos no cabrían.
    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final s in ReportState.values)
              ChoiceChip(
                label: Text(s.label),
                selected: _state == s,
                onSelected: (_) => setState(() => _state = s),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            ChoiceChip(
              label: const Text('Resumido (recomendado)'),
              selected: !_full,
              onSelected: (_) => setState(() => _full = false),
            ),
            ChoiceChip(
              label: const Text('Completo'),
              selected: _full,
              onSelected: (_) => setState(() => _full = true),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _full
              ? 'El detalle de cada juego. Puede ser muy largo.'
              : widget.format == ReportFormat.pdf
              ? 'Una fila por juego y los ganadores.'
              : 'Cinco hojas con filtros, sin una hoja por juego.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          icon: const Icon(Icons.download_rounded),
          label: Text(
            'Descargar ${_state.description} ($total)',
            textAlign: TextAlign.center,
          ),
          onPressed: total == 0
              ? null
              : () => Navigator.of(
                  context,
                ).pop(ReportChoice.many(_state, full: _full)),
        ),
        const SizedBox(height: 12),
        const Text('O toca un juego para descargar solo ese, completo:'),
        const SizedBox(height: 8),
        TextField(
          decoration: const InputDecoration(
            isDense: true,
            prefixIcon: Icon(Icons.search),
            hintText: 'Buscar juego, lotería o fecha',
          ),
          onChanged: (v) => setState(() => _query = v.trim()),
        ),
        const SizedBox(height: 4),
      ],
    );

    return AlertDialog(
      title: Text(widget.format.title),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      content: SizedBox(
        width: 460,
        height: height,
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: controls),
            if (visible.isEmpty)
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: Text('No hay juegos que mostrar.')),
                ),
              )
            else
              SliverList.builder(
                itemCount: visible.length,
                itemBuilder: (_, i) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(icon),
                  title: Text(visible[i].title),
                  subtitle: Text(visible[i].detail),
                  onTap: () => Navigator.of(
                    context,
                  ).pop(ReportChoice.game(visible[i].id, gold: visible[i].gold)),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
      ],
    );
  }
}
