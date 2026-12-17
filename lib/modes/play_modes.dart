// Modalidades abiertas: el administrador elige qué se juega y las demás quedan
// bloqueadas. El servidor es quien hace cumplir el bloqueo.
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/gold/gold_api.dart';
import 'package:base_app/gold/gold_widgets.dart';

/// Valores de los selectores del jugador: 0 es Gold; 2 a 5, las cifras.
const playModeNames = {
  0: 'Gold',
  2: '2 cifras',
  3: '3 cifras',
  4: '4 cifras',
  5: 'Quinta',
};

String _key(int mode) => mode == 0 ? 'gold' : '$mode';

class PlayModes {
  static final closed = ValueNotifier<Set<int>>(const {});

  static Set<int> _closedFrom(dynamic data) {
    final open = (data['open'] as List).map((e) => '$e').toSet();
    return {
      for (final m in playModeNames.keys)
        if (!open.contains(_key(m))) m,
    };
  }

  static Future<void> refresh() async {
    try {
      final res = await GoldApi().request('GET', '/games/modes');
      closed.value = _closedFrom(res['data']);
    } catch (_) {
      // Sin conexión se deja como estaba: el servidor igual bloquea
    }
  }

  static Future<void> save(Set<int> open) async {
    final res = await GoldApi().request('PUT', '/admin/play-modes', {
      'open': [for (final m in open) _key(m)],
    });
    closed.value = _closedFrom(res['data']);
  }

  static String get openNames => [
    for (final e in playModeNames.entries)
      if (!closed.value.contains(e.key)) e.value,
  ].join(', ');
}

/// Tarjeta del administrador para abrir y bloquear modalidades.
class PlayModesCard extends StatefulWidget {
  const PlayModesCard({super.key});

  @override
  State<PlayModesCard> createState() => _PlayModesCardState();
}

class _PlayModesCardState extends State<PlayModesCard> {
  Set<int>? _picked;
  bool _busy = false;

  Set<int> get _saved =>
      playModeNames.keys.toSet().difference(PlayModes.closed.value);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await PlayModes.refresh();
    if (mounted) setState(() => _picked = _saved);
  }

  Future<void> _save(Set<int> open) async {
    final blocked = [
      for (final e in playModeNames.entries)
        if (!open.contains(e.key)) e.value,
    ].join(', ');
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Cambiar lo que se juega?',
      message: blocked.isEmpty
          ? 'Todas las modalidades quedan abiertas.'
          : 'Nadie podrá hacer reservas nuevas en: $blocked. Las reservas ya '
                'hechas se conservan.',
      okText: 'Sí, cambiar',
      icon: Icons.lock_outline,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await PlayModes.save(open);
      _picked = _saved;
    } catch (e) {
      if (mounted) {
        await AppDialogs.error(
          context: context,
          title: 'No se pudo guardar',
          message: '$e',
        );
      }
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final picked = _picked;
    final changed = picked != null && !setEquals(picked, _saved);

    return GoldBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '¿Qué se juega ahora?',
            style: text.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 4),
          if (picked == null)
            const LinearProgressIndicator()
          else ...[
            Text(
              PlayModes.closed.value.isEmpty
                  ? 'Todas las modalidades están abiertas.'
                  : 'Abierto: ${PlayModes.openNames}. Lo demás está bloqueado.',
            ),
            const SizedBox(height: 4),
            const Text('Deja marcado solo lo que vas a jugar y guarda.'),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final e in playModeNames.entries)
                  FilterChip(
                    label: Text(e.value),
                    avatar: picked.contains(e.key)
                        ? null
                        : const Icon(Icons.lock_outline, size: 16),
                    selected: picked.contains(e.key),
                    onSelected: _busy
                        ? null
                        : (on) => setState(
                            () => _picked = on
                                ? {...picked, e.key}
                                : picked.difference({e.key}),
                          ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: goldAccent,
                    foregroundColor: const Color(0xFF1A1300),
                  ),
                  onPressed: changed && picked.isNotEmpty && !_busy
                      ? () => _save(picked)
                      : null,
                  child: const Text('Guardar'),
                ),
                if (PlayModes.closed.value.isNotEmpty)
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => _save(playModeNames.keys.toSet()),
                    child: const Text('Abrir todas'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
