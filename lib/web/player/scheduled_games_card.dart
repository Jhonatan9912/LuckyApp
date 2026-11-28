// lib/web/player/scheduled_games_card.dart
//
// "Tu próximo sorteo": datos del juego reservado, visibles en la página Jugar.
import 'package:flutter/material.dart';

import 'package:base_app/core/utils/lottery_number_format.dart';

import '../theme/web_palette.dart';
import '../widgets/web_ui.dart';

class _PendingGame {
  final int id;
  final String lottery;
  final DateTime? date;
  final String time; // HH:mm[:ss]
  final List<int> numbers;

  const _PendingGame(this.id, this.lottery, this.date, this.time, this.numbers);

  bool get scheduled => date != null && time.isNotEmpty;
}

/// Juegos del usuario sin ganador en la modalidad actual.
class ScheduledGamesCard extends StatelessWidget {
  final List<Map<String, dynamic>> history;
  final int digits;

  /// Juego cuyos números ya se ven en las balotas.
  final int? shownGameId;

  const ScheduledGamesCard({
    super.key,
    required this.history,
    required this.digits,
    this.shownGameId,
  });

  List<_PendingGame> get _pending => [
    for (final it in history)
      if (it['winning_number'] == null &&
          (it['digits'] as num?)?.toInt() == digits &&
          it['game_id'] is num)
        _PendingGame(
          (it['game_id'] as num).toInt(),
          (it['lottery_name'] ?? '').toString().trim(),
          DateTime.tryParse((it['scheduled_date'] ?? '').toString()),
          (it['scheduled_time'] ?? '').toString().trim(),
          [
            for (final n in (it['numbers'] as List? ?? const []))
              (n as num).toInt(),
          ],
        ),
  ];

  static String _date(DateTime d) {
    const days = [
      'lunes', 'martes', 'miércoles', 'jueves', 'viernes', 'sábado', 'domingo',
    ];
    const months = [
      'enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio',
      'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre',
    ];
    final day = days[d.weekday - 1];
    return '${day[0].toUpperCase()}${day.substring(1)} ${d.day} de ${months[d.month - 1]}';
  }

  static String _time(String raw) {
    final parts = raw.split(':');
    final h = int.tryParse(parts.first);
    if (h == null || parts.length < 2) return raw;
    final h12 = h % 12 == 0 ? 12 : h % 12;
    return '$h12:${parts[1]} ${h < 12 ? 'a. m.' : 'p. m.'}';
  }

  @override
  Widget build(BuildContext context) {
    final games = _pending;
    if (games.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < games.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _tile(games[i]),
          ],
        ],
      ),
    );
  }

  Widget _tile(_PendingGame g) {
    return WebPanel(
      highlight: g.scheduled,
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                g.scheduled
                    ? Icons.event_available_rounded
                    : Icons.hourglass_empty_rounded,
                color: WebPalette.goldLight,
                size: 22,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  g.scheduled
                      ? 'Tu sorteo está programado · Juego #${g.id}'
                      : 'Juego #${g.id} · Sorteo por programar',
                  style: WebPalette.display(16, weight: FontWeight.w800),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (g.scheduled)
            Wrap(
              spacing: 28,
              runSpacing: 10,
              children: [
                _fact('Lotería', g.lottery.isEmpty ? '—' : g.lottery),
                _fact('Fecha', _date(g.date!)),
                _fact('Hora', _time(g.time)),
              ],
            )
          else
            Text(
              'Cuando el administrador programe el sorteo, aquí verás la lotería, la fecha y la hora.',
              style: WebPalette.body(13.5),
            ),
          if (g.id != shownGameId) ...[
            const SizedBox(height: 12),
            _fact(
              'Tus números',
              g.numbers.map((n) => formatGameNumber(n, digits)).join('  ·  '),
            ),
          ],
        ],
      ),
    );
  }

  Widget _fact(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: WebPalette.body(12)),
        const SizedBox(height: 2),
        Text(
          value,
          style: WebPalette.body(
            15,
            weight: FontWeight.w800,
            color: WebPalette.goldLight,
          ),
        ),
      ],
    );
  }
}
