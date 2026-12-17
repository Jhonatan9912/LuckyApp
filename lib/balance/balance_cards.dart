// Tarjetas del saldo de comisiones: pedir suscripción (usuario) y revisarla
// (administrador). Se usan igual en la web y en la app.
import 'package:flutter/material.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/gold/gold_api.dart';
import 'package:base_app/gold/gold_widgets.dart';

import 'balance_api.dart';
import 'client_balances.dart';

final _goldButton = FilledButton.styleFrom(
  backgroundColor: goldAccent,
  foregroundColor: const Color(0xFF1A1300),
);

/// "Usar mi saldo": cuánto hay y qué suscripción se puede pedir con él.
class UseBalanceCard extends StatefulWidget {
  final BalanceApi? api;

  /// Se llama cuando cambia el saldo, para refrescar los totales de la pantalla.
  final VoidCallback? onChanged;
  const UseBalanceCard({super.key, this.api, this.onChanged});

  @override
  State<UseBalanceCard> createState() => _UseBalanceCardState();
}

class _UseBalanceCardState extends State<UseBalanceCard> {
  late final BalanceApi _api = widget.api ?? BalanceApi();
  Map<String, dynamic>? _state;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final state = await _api.mine();
      if (mounted) {
        setState(() {
          _state = state;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _ask(Map<String, dynamic> plan) async {
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Pedir ${plan['name']}?',
      message:
          'Se apartan ${goldMoney(plan['price'] as num)} de tu saldo. El '
          'administrador activa el plan por 30 días; si lo rechaza, el saldo '
          'vuelve a tu cuenta.',
      okText: 'Sí, pedir plan',
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await _api.requestPlan('${plan['id']}');
    } catch (e) {
      if (mounted) {
        await AppDialogs.error(
          context: context,
          title: 'No se pudo pedir',
          message: '$e',
        );
      }
    }
    await _load();
    balancesChanged.value++;
    widget.onChanged?.call();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final state = _state;
    final request = state?['request'] as Map?;
    final pending = request?['status'] == 'pending';
    final available = (state?['available'] as num?)?.toInt() ?? 0;

    return GoldBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Usar mi saldo',
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Actualizar',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: _load,
              ),
            ],
          ),
          if (_error != null)
            Text(_error!)
          else if (state == null)
            const LinearProgressIndicator()
          else ...[
            Text(
              'Saldo disponible: ${goldMoney(available)}',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 4),
            const Text(
              'Úsalo para reservar Gold (en la pantalla de juego) o para pedir '
              'una suscripción. Lo que no uses lo puedes retirar.',
            ),
            const SizedBox(height: 10),
            if (pending)
              Text(
                'Solicitud en espera: ${request!['plan']} · '
                '${goldMoney(request['amount'] as num)}. El administrador la '
                'activará.',
                style: const TextStyle(fontWeight: FontWeight.w800),
              )
            else if (state['active_plan'] == true)
              const Text(
                'Ya tienes un plan activo. Podrás pedir otro con tu saldo '
                'cuando venza.',
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final p in state['plans'] as List)
                    FilledButton(
                      style: _goldButton,
                      onPressed: _busy || available < (p['price'] as num)
                          ? null
                          : () => _ask(Map<String, dynamic>.from(p as Map)),
                      child: Text(
                        '${p['name']} · ${goldMoney(p['price'] as num)}',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                    ),
                ],
              ),
            if (!pending && request?['status'] == 'rejected')
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Tu última solicitud fue rechazada y el saldo volvió.',
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Solicitudes de suscripción pagadas con saldo, para el administrador.
class BalanceRequestsCard extends StatefulWidget {
  final BalanceApi? api;
  final VoidCallback? onChanged;
  const BalanceRequestsCard({super.key, this.api, this.onChanged});

  @override
  State<BalanceRequestsCard> createState() => _BalanceRequestsCardState();
}

class _BalanceRequestsCardState extends State<BalanceRequestsCard> {
  late final BalanceApi _api = widget.api ?? BalanceApi();
  List<Map<String, dynamic>>? _items;
  String? _error;
  bool _busy = false;
  int _limit = 10;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items = await _api.pending();
      if (mounted) {
        setState(() {
          _items = items;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _review(Map<String, dynamic> r, bool approve) async {
    final amount = goldMoney(r['amount'] as num);
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: approve ? '¿Activar el plan?' : '¿Rechazar la solicitud?',
      message: approve
          ? '${r['name']} queda con ${r['plan']} por 30 días y se descuentan '
                '$amount de su saldo. No se puede deshacer.'
          : '$amount vuelven al saldo de ${r['name']}.',
      okText: approve ? 'Sí, activar' : 'Sí, rechazar',
      destructive: !approve,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await _api.review(r['id'] as int, approve: approve);
    } catch (e) {
      if (mounted) {
        await AppDialogs.error(
          context: context,
          title: 'No se pudo',
          message: '$e',
        );
      }
    }
    await _load();
    widget.onChanged?.call();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final items = _items;
    return GoldBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Suscripciones pedidas con saldo'
                  '${items == null || items.isEmpty ? '' : ' (${items.length})'}',
                  style: text.titleMedium,
                ),
              ),
              IconButton(
                tooltip: 'Actualizar',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: _load,
              ),
            ],
          ),
          if (_error != null)
            Text(_error!)
          else if (items == null)
            const LinearProgressIndicator()
          else if (items.isEmpty)
            const Text('No hay solicitudes pendientes.')
          else
            for (final r in items.take(_limit)) ...[
              const Divider(),
              Text(
                '${r['name']} · ${r['phone']} · ${r['code']}',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              Text(
                '${r['plan']} · ${goldMoney(r['amount'] as num)} de su saldo',
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(
                    style: _goldButton,
                    onPressed: _busy ? null : () => _review(r, true),
                    child: const Text(
                      'Activar plan',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: _busy ? null : () => _review(r, false),
                    child: const Text('Rechazar'),
                  ),
                ],
              ),
            ],
          if (items != null && items.length > _limit)
            TextButton(
              onPressed: () => setState(() => _limit += 10),
              child: Text('Ver más (${items.length - _limit} restantes)'),
            ),
        ],
      ),
    );
  }
}
