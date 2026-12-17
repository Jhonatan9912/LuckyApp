// Pantalla del jugador de Gold. La usan la web (como sección) y la app.
import 'dart:async';

import 'package:flutter/material.dart';

import 'package:base_app/core/ui/dialogs.dart';

import 'gold_api.dart';
import 'gold_widgets.dart';

class GoldPlayView extends StatefulWidget {
  final GoldApi? api;

  /// Selector de modalidad (y pestañas en la app): Gold se juega en la misma
  /// pantalla que los demás juegos.
  final Widget? header;
  final bool historyOnly;

  /// Para refrescar el saldo que se muestra fuera de esta vista.
  final VoidCallback? onBalanceUsed;
  const GoldPlayView({
    super.key,
    this.api,
    this.header,
    this.historyOnly = false,
    this.onBalanceUsed,
  });

  @override
  State<GoldPlayView> createState() => _GoldPlayViewState();
}

class _GoldPlayViewState extends State<GoldPlayView> {
  late final GoldApi _api = widget.api ?? GoldApi();
  Map<String, dynamic>? _state;
  String? _error;
  final Set<int> _selected = {};
  bool _busy = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    // Otros jugadores van tomando números: el cuadro se actualiza solo
    _timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!_busy) _load();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Set<int> _numbers(String key) => {
    for (final n in (_state?['board']?[key] as List? ?? const []))
      (n as num).toInt(),
  };

  Future<void> _load() async {
    try {
      final state = await _api.state();
      if (!mounted) return;
      setState(() {
        _state = state;
        _error = null;
        final available = _numbers('available');
        _selected.removeWhere((n) => !available.contains(n));
        if (_canChoose) _selected.addAll(_numbers('required'));
      });
    } on GoldException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Map<String, dynamic>? get _ticket =>
      _state?['ticket'] as Map<String, dynamic>?;

  bool get _canChoose {
    final state = _state;
    if (state == null || state['configured'] != true) return false;
    final ticket = _ticket;
    return (ticket == null || ticket['status'] == 'rejected') &&
        state['game']['accepting'] == true;
  }

  void _toggle(int n) {
    if (_numbers('required').contains(n)) return; // obligatorios de la vuelta
    setState(() {
      if (!_selected.remove(n) && _selected.length < 5) _selected.add(n);
    });
  }

  Future<void> _reserve() async {
    final state = _state!;
    final total = (state['total'] as num).toInt();
    final prizes = goldPrizes(state);
    final payment = state['payment'] as Map<String, dynamic>;
    final numbers = _selected.toList()..sort();

    if (state['auto_approved'] == true) {
      await _reserveApproved(numbers, total, prizes);
      return;
    }

    final ok = await _paymentDialog(
      title: '¿Reservar estos números?',
      note: '${goldNumbers(numbers)}\nNo podrás cambiarlos ni cancelarlos.',
      payment: payment,
      total: total,
      prizes: prizes,
      okText: 'Sí, reservar',
      cancelText: 'Volver',
    );
    if (ok != true || !mounted) return;

    setState(() => _busy = true);
    try {
      await _api.reserve(numbers, total, prizes);
      _selected.clear();
      await _load();
      if (!mounted) return;
      await _paymentDialog(
        title: 'Números pendientes de pago',
        note:
            'Recuerda que para jugar debes consignar. Cuando el administrador '
            'confirme tu pago verás "Reservado".',
        payment: payment,
        total: total,
        prizes: prizes,
        okText: 'Entendido',
      );
    } on GoldException catch (e) {
      await _load();
      if (!mounted) return;
      await AppDialogs.error(
        context: context,
        title: 'No se pudo reservar',
        message: e.message,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Reserva del administrador: queda confirmada, sin datos de consignación.
  Future<void> _reserveApproved(
    List<int> numbers,
    int total,
    List<int> prizes,
  ) async {
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Reservar estos números?',
      message:
          '${goldNumbers(numbers)}\nQuedan reservados de inmediato y no podrás '
          'cambiarlos.',
      okText: 'Sí, reservar',
      icon: Icons.check_circle_outline,
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      await _api.reserve(numbers, total, prizes);
      _selected.clear();
      await _load();
    } on GoldException catch (e) {
      await _load();
      if (!mounted) return;
      await AppDialogs.error(
        context: context,
        title: 'No se pudo reservar',
        message: e.message,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Reserva pagada con el saldo de comisiones: queda aprobada al instante.
  Future<void> _reserveWithBalance() async {
    final state = _state!;
    final total = (state['total'] as num).toInt();
    final prizes = goldPrizes(state);
    final balance = (state['balance'] as num).toInt();
    final numbers = _selected.toList()..sort();
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Pagar con tu saldo?',
      message:
          '${goldNumbers(numbers)}\nSe descuentan ${goldMoney(total)} de tu '
          'saldo (te quedan ${goldMoney(balance - total)}). Quedan reservados '
          'de inmediato y no podrás cambiarlos ni pedir el dinero de vuelta.',
      okText: 'Sí, pagar con saldo',
      icon: Icons.account_balance_wallet_outlined,
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      await _api.reserve(numbers, total, prizes, useBalance: true);
      widget.onBalanceUsed?.call();
      _selected.clear();
      await _load();
    } on GoldException catch (e) {
      await _load();
      if (!mounted) return;
      await AppDialogs.error(
        context: context,
        title: 'No se pudo reservar',
        message: e.message,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Solo aparece para quien tiene saldo; se activa si alcanza para todo.
  Widget _balanceOption(Map<String, dynamic> state) {
    final balance = (state['balance'] as num?)?.toInt() ?? 0;
    if (balance <= 0) return const SizedBox.shrink();
    final enough = balance >= (state['total'] as num);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          icon: const Icon(Icons.account_balance_wallet_outlined, size: 18),
          onPressed: enough && _selected.length == 5 && !_busy
              ? _reserveWithBalance
              : null,
          label: Text(
            enough
                ? 'Pagar con mi saldo (tienes ${goldMoney(balance)})'
                : 'Tu saldo (${goldMoney(balance)}) no alcanza para pagar',
          ),
        ),
      ),
    );
  }

  Future<bool?> _paymentDialog({
    required String title,
    required String note,
    required Map<String, dynamic> payment,
    required int total,
    required List<int> prizes,
    required String okText,
    String? cancelText,
  }) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: Text(title),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(note, textAlign: TextAlign.center),
                const SizedBox(height: 12),
                GoldPrizeCard(prizes),
                const SizedBox(height: 10),
                GoldPaymentCard(payment: payment, total: total),
              ],
            ),
          ),
        ),
        actions: [
          if (cancelText != null)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(cancelText),
            ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(okText),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    if (state == null) {
      final waiting = Center(
        child: _error == null
            ? const CircularProgressIndicator()
            : Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: _load,
                      child: const Text('Reintentar'),
                    ),
                  ],
                ),
              ),
      );
      // Mientras carga se puede seguir cambiando de modalidad
      final header = widget.header;
      return header == null
          ? waiting
          : Column(
              children: [
                Padding(padding: const EdgeInsets.all(16), child: header),
                Expanded(child: waiting),
              ],
            );
    }

    return Column(
      children: [
        Expanded(
          child: RefreshIndicator(
            onRefresh: _load,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.header != null) ...[
                          widget.header!,
                          const SizedBox(height: 16),
                        ],
                        if (widget.historyOnly)
                          ..._historyContent(context, state)
                        else
                          ..._content(context, state),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_canChoose && !widget.historyOnly) _reserveBar(context, state),
      ],
    );
  }

  List<Widget> _historyContent(
    BuildContext context,
    Map<String, dynamic> state,
  ) {
    final items = [
      for (final h in state['history'] as List? ?? const [])
        h as Map<String, dynamic>,
    ];
    return items.isEmpty
        ? const [
            GoldBox(
              child: Text(
                'Todavía no has jugado Gold.',
                textAlign: TextAlign.center,
              ),
            ),
          ]
        : _history(context, items);
  }

  List<Widget> _content(BuildContext context, Map<String, dynamic> state) {
    final text = Theme.of(context).textTheme;
    const gap = SizedBox(height: 12);
    final history = [
      for (final h in state['history'] as List? ?? const [])
        h as Map<String, dynamic>,
    ];

    if (state['configured'] != true) {
      return [
        const GoldBox(
          child: Text(
            'Gold todavía no está disponible. Vuelve pronto.',
            textAlign: TextAlign.center,
          ),
        ),
        ..._history(context, history),
      ];
    }

    final game = state['game'] as Map<String, dynamic>;
    final payment = state['payment'] as Map<String, dynamic>;
    final total = (state['total'] as num).toInt();
    final ticket = _ticket;
    final status = ticket?['status'];

    return [
      Text(
        'Gold #${game['id']}',
        style: text.titleLarge?.copyWith(fontWeight: FontWeight.w900),
      ),
      Text(goldSchedule(game)),
      gap,
      GoldPrizeCard(goldPrizes(state)),
      gap,
      if (ticket != null) ...[
        GoldBox(
          tint: switch (status) {
            'approved' => goldGreen,
            'rejected' => goldRed,
            _ => goldOrange,
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GoldStatusChip('$status'),
              const SizedBox(height: 10),
              GoldBalls(ticket['numbers'] as List),
              const SizedBox(height: 10),
              if (ticket['paid_with_balance'] == true)
                const Text(
                  'Pagado con tu saldo.',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              Text(switch (status) {
                'approved' =>
                  'Pago confirmado. Tus números ya están reservados. '
                      '¡Mucha suerte!',
                'rejected' =>
                  'No se confirmó tu pago y esos números quedaron libres. '
                      'Puedes volver a escoger.',
                _ =>
                  'Falta confirmar tu pago de ${goldMoney(ticket['amount'])}. '
                      'Estos números aún no participan.',
              }),
            ],
          ),
        ),
        gap,
      ],
      // A dónde pagar: antes de reservar y mientras el pago esté pendiente
      if (status != 'approved') ...[
        GoldPaymentCard(
          payment: payment,
          total: status == 'pending'
              ? (ticket!['amount'] as num).toInt()
              : total,
        ),
        gap,
      ],
      if (ticket == null || status == 'rejected')
        if (game['accepting'] != true)
          GoldBox(
            tint: goldRed,
            child: Text(
              state['mode_closed'] as String? ??
                  'Las reservas de este juego ya cerraron porque llegó la hora '
                      'del sorteo. Podrás jugar cuando se anuncie el ganador.',
            ),
          )
        else ...[
          Text(
            'Escoge tus 5 números',
            style: text.titleMedium?.copyWith(fontWeight: FontWeight.w800),
          ),
          Text(
            'Valor por número: ${goldMoney(state['price_per_number'])}. '
            'Vuelta ${state['board']['round']}. Los tachados no están '
            'disponibles.',
          ),
          if (_numbers('required').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Los de borde grueso son obligatorios para completar la vuelta.',
                style: text.bodySmall,
              ),
            ),
          gap,
          GoldNumberGrid(
            available: _numbers('available'),
            required: _numbers('required'),
            selected: _selected,
            onTap: _toggle,
          ),
        ],
      ..._history(context, [
        for (final h in history)
          if (h['id'] != ticket?['id']) h,
      ]),
    ];
  }

  Widget _reserveBar(BuildContext context, Map<String, dynamic> state) {
    final numbers = _selected.toList()..sort();
    return Material(
      elevation: 8,
      color: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${numbers.length} de 5 · Total '
                              '${goldMoney(state['total'])}',
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            Text(
                              numbers.isEmpty
                                  ? 'Toca los números'
                                  : goldNumbers(numbers),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        onPressed: numbers.length == 5 && !_busy
                            ? _reserve
                            : null,
                        child: Text(_busy ? 'Reservando…' : 'Reservar'),
                      ),
                    ],
                  ),
                  _balanceOption(state),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _history(
    BuildContext context,
    List<Map<String, dynamic>> items,
  ) {
    if (items.isEmpty) return const [];
    return [
      const SizedBox(height: 24),
      Text(
        'Mis juegos Gold',
        style: Theme.of(
          context,
        ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
      ),
      for (final h in items)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: GoldBox(
            tint: h['won'] == true ? goldGreen : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Gold #${h['game_id']}',
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                    GoldStatusChip('${h['status']}'),
                  ],
                ),
                const SizedBox(height: 6),
                Text(goldNumbers(h['numbers'] as List)),
                Text(goldSchedule(h)),
                if (goldPrizes(h).length == 1)
                  Text('Premio: ${goldMoney(goldPrizes(h).first)}')
                else
                  for (var i = 0; i < goldPrizes(h).length; i++)
                    Text('${goldPlaces[i]}: ${goldMoney(goldPrizes(h)[i])}'),
                const SizedBox(height: 4),
                if (goldWinning(h).isEmpty)
                  const Text('Sin resultado todavía')
                else ...[
                  Text(
                    '${goldWinning(h).length > 1 ? 'Números ganadores' : 'Número ganador'}: '
                    '${goldWinningText(h)}',
                  ),
                  if (h['won'] == true) ...[
                    const Text(
                      '🏆 ¡Ganaste!',
                      style: TextStyle(fontWeight: FontWeight.w900),
                    ),
                    for (final line in goldHitLines(h))
                      Text(
                        line,
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                  ],
                ],
              ],
            ),
          ),
        ),
    ];
  }
}
