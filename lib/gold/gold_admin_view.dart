// Administración de Gold dentro de las pantallas "Jugadores" y "Juegos" del
// panel web y del tablero admin de la app, junto a las demás modalidades.
import 'package:base_app/core/utils/time12.dart';
import 'package:flutter/material.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/presentation/screens/admin_dashboard/widgets/games_report.dart';
import 'package:base_app/presentation/screens/admin_dashboard/widgets/report_delivery.dart';

import 'gold_api.dart';
import 'gold_widgets.dart';

enum _Tab {
  players('Jugadores'),
  games('Juegos'),
  payment('Premios, valor y pago');

  final String label;
  const _Tab(this.label);
}

enum GoldSection { players, games }

const goldPrizeKeys = ['prize', 'prize2', 'prize3'];

class GoldAdminView extends StatefulWidget {
  final GoldApi? api;
  final GoldSection section;

  /// Juego que se muestra al abrir Jugadores (si no, el abierto).
  final int? initialGameId;

  /// true cuando la pantalla que la contiene ya se desplaza (panel web).
  final bool embedded;
  final ScrollController? scrollController;
  const GoldAdminView({
    super.key,
    required this.section,
    this.api,
    this.initialGameId,
    this.embedded = false,
    this.scrollController,
  });

  @override
  State<GoldAdminView> createState() => _GoldAdminViewState();
}

class _GoldAdminViewState extends State<GoldAdminView> {
  late final GoldApi _api = widget.api ?? GoldApi();
  late _Tab _tab = widget.section == GoldSection.players
      ? _Tab.players
      : _Tab.games;
  List<_Tab> get _tabs => widget.section == GoldSection.players
      ? const [_Tab.players]
      : const [_Tab.games, _Tab.payment];
  bool _showRejected = false;
  List<Map<String, dynamic>>? _games;
  List<Map<String, dynamic>> _tickets = const [];
  Map<String, dynamic>? _settings;
  late int? _gameId = widget.initialGameId;
  String _query = '';
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final games = await _api.games();
      final settings = await _api.settings();
      var gameId = _gameId;
      if (!games.any((g) => g['id'] == gameId)) {
        gameId = _openGame(games)?['id'] as int?;
      }
      final tickets = gameId == null
          ? <Map<String, dynamic>>[]
          : await _api.tickets(gameId);
      if (!mounted) return;
      setState(() {
        // Sin datos de pago, lo primero es configurarlos
        if (_games == null &&
            settings == null &&
            widget.section == GoldSection.games) {
          _tab = _Tab.payment;
        }
        _games = games;
        _settings = settings;
        _gameId = gameId;
        _tickets = tickets;
        _error = null;
      });
    } on GoldException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  static Map<String, dynamic>? _openGame(List<Map<String, dynamic>> games) {
    for (final g in games) {
      if (g['closed'] != true) return g;
    }
    return games.isEmpty ? null : games.first;
  }

  void _toast(String text) => ScaffoldMessenger.of(
    context,
  ).showAppSnackBar(SnackBar(content: Text(text)));

  /// Ejecuta un cambio, avisa el resultado y recarga.
  Future<bool> _run(
    Future<void> Function() action,
    String Function() done,
  ) async {
    if (_busy) return false;
    setState(() => _busy = true);
    var ok = false;
    try {
      await action();
      ok = true;
      if (mounted) _toast(done());
    } on GoldException catch (e) {
      if (mounted) {
        await AppDialogs.error(
          context: context,
          title: 'No se pudo completar',
          message: e.message,
        );
      }
    }
    await _load();
    if (mounted) setState(() => _busy = false);
    return ok;
  }

  // ───────────────────────── Pagos ─────────────────────────

  Future<void> _review(Map<String, dynamic> t, {required bool approve}) async {
    final numbers = goldNumbers(t['numbers'] as List);
    final money = goldMoney(t['amount']);
    final referral = t['referral_preview'] as Map<String, dynamic>?;
    final confirmed = await AppDialogs.confirmPlain(
      context: context,
      title: approve
          ? '¿Seguro que ya pagó?'
          : '¿Seguro que quieres liberar los números?',
      message: approve
          ? 'Antes de confirmar, revisa que los $money de ${t['name']} SÍ '
                'llegaron a tu cuenta.\nLos números $numbers quedarán '
                'reservados.'
                '${referral == null ? '' : '\n${referral['name']} ganará ${goldMoney(referral['amount'] as num)} de comisión por invitarle.'}'
                '\nEsto NO se puede deshacer.'
          : 'Vas a rechazar a ${t['name']} ($money).\nLos números $numbers '
                'quedarán libres para otros jugadores. Esto no se puede '
                'deshacer.',
      okText: approve ? 'Sí, pagó' : 'Sí, liberar',
      destructive: !approve,
      icon: approve ? Icons.check_circle_outline : Icons.warning_amber_rounded,
    );
    if (!confirmed || !mounted) return;
    Map<String, dynamic>? commission;
    final ok = await _run(
      () async {
        final data = await _api.review(t['id'] as int, approve: approve);
        commission = data['referral'] as Map<String, dynamic>?;
      },
      () {
        if (!approve) return 'Números liberados';
        final c = commission;
        if (c == null || c['failed'] == true) return 'Pago aprobado';
        return 'Pago aprobado. Comisión de ${goldMoney(c['amount'])} para '
            'quien lo invitó.';
      },
    );
    if (!ok || commission?['failed'] != true || !mounted) return;
    await AppDialogs.error(
      context: context,
      title: 'La comisión no se registró',
      message:
          'El pago de ${t['name']} quedó aprobado, pero no se pudo guardar la '
          'comisión de ${goldMoney(commission!['amount'])} para quien lo invitó. '
          'Avisa a soporte.',
    );
  }

  // ───────────────────────── Sorteo ─────────────────────────

  Future<void> _schedule(Map<String, dynamic> game) async {
    List<Map<String, dynamic>> lotteries;
    try {
      lotteries = await _api.lotteries();
    } on GoldException catch (e) {
      if (mounted) _toast(e.message);
      return;
    }
    if (!mounted) return;
    final values = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _ScheduleDialog(game: game, lotteries: lotteries),
    );
    if (values == null || !mounted) return;
    await _run(
      () => _api.schedule(game['id'] as int, values),
      () => 'Sorteo programado',
    );
  }

  Future<void> _winner(Map<String, dynamic> game) async {
    final prizes = goldPrizes(game);
    if (prizes.isEmpty) {
      _toast('Primero configura el premio en Premios, valor y pago.');
      return;
    }
    final numbers = await showDialog<List<int>>(
      context: context,
      builder: (_) => _WinnerDialog(prizes),
    );
    if (numbers == null || !mounted) return;
    final single = numbers.length == 1;
    final listed = [
      for (var i = 0; i < numbers.length; i++)
        '${single ? 'Número ganador' : goldPlaces[i]}: '
            '${goldNumber(numbers[i])} (${goldMoney(prizes[i])})',
    ].join('\n');
    final confirmed = await AppDialogs.confirmPlain(
      context: context,
      title: single ? '¿Publicar el ganador?' : '¿Publicar los ganadores?',
      message:
          'Gold #${game['id']}\n$listed\nEl juego se cierra, se avisa a los '
          'jugadores y se abre uno nuevo. Esto no se puede deshacer.',
      okText: 'Sí, publicar',
      destructive: true,
      icon: Icons.emoji_events_outlined,
    );
    if (!confirmed || !mounted) return;
    Map<String, dynamic>? result;
    await _run(() async {
      result = await _api.setWinners(game['id'] as int, numbers);
    }, () => 'Ganadores publicados');
    if (result == null || !mounted) return;
    final byPlace = result!['winners_by_place'] as List;
    final detail = [
      if (byPlace.length > 1)
        for (var i = 0; i < byPlace.length; i++)
          '${goldPlaces[i]}: ${byPlace[i]} ganador(es)',
    ].join('\n');
    await AppDialogs.success(
      context: context,
      title: 'Ganadores publicados',
      message:
          'Jugadores ganadores: ${result!['winners']}\n$detail\nEn Jugadores '
          'ves cuánto ganó cada uno.',
      okText: 'OK',
    );
  }

  // ───────────────────────── Reportes ─────────────────────────

  Future<void> _report(ReportFormat format) async {
    final games = [
      for (final g in _games ?? const <Map<String, dynamic>>[])
        if ((g['pending'] + g['approved'] + g['rejected']) > 0)
          ReportGame(
            id: g['id'] as int,
            closed: g['closed'] == true,
            title: 'Gold #${g['id']}',
            detail: [
              g['closed'] == true
                  ? 'Cerrado, ganó ${goldWinningText(g)}'
                  : 'Activo',
              '${g['pending'] + g['approved']} reservas',
              goldSchedule(g),
            ].join(' · '),
          ),
    ];
    if (games.isEmpty) {
      _toast('Todavía no hay juegos Gold con reservas.');
      return;
    }
    final choice = await pickReport(context, format, games);
    if (choice == null || !mounted) return;
    _toast('Generando el reporte…');
    try {
      final file = await fetchReport(format, choice, gold: true);
      if (mounted) await deliverReport(context, file);
    } catch (e) {
      if (mounted) _toast('No se pudo descargar el reporte.');
    }
  }

  // ───────────────────────── Interfaz ─────────────────────────

  @override
  Widget build(BuildContext context) {
    final games = _games;
    if (games == null) {
      return Center(
        child: _error == null
            ? const CircularProgressIndicator()
            : Column(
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
      );
    }

    final content = Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_tabs.length > 1)
                  for (final tab in _tabs)
                    ChoiceChip(
                      label: Text(tab.label),
                      selected: _tab == tab,
                      onSelected: (_) => setState(() => _tab = tab),
                    ),
                IconButton(
                  tooltip: 'Actualizar',
                  icon: const Icon(Icons.refresh_rounded),
                  onPressed: _load,
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_settings?['prize'] == null && _tab != _Tab.payment) ...[
              const GoldBox(
                tint: goldOrange,
                child: Text(
                  'Gold aún no está disponible para los jugadores. Configura '
                  'los premios, el valor y los datos de pago en Juegos → Gold.',
                ),
              ),
              const SizedBox(height: 12),
            ],
            if (_error != null) Text(_error!),
            ...switch (_tab) {
              _Tab.players => _playersTab(games),
              _Tab.games => _gamesTab(games),
              _Tab.payment => [
                _PaymentForm(
                  key: ValueKey('${_settings?.values.join('|')}'),
                  settings: _settings,
                  busy: _busy,
                  onSave: (values) => _run(
                    () => _api.saveSettings(values),
                    () => 'Datos guardados',
                  ),
                ),
              ],
            },
          ],
        ),
      ),
    );

    if (widget.embedded) return content;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        controller: widget.scrollController,
        padding: const EdgeInsets.all(16),
        children: [content],
      ),
    );
  }

  List<Widget> _playersTab(List<Map<String, dynamic>> games) {
    Map<String, dynamic>? game;
    for (final g in games) {
      if (g['id'] == _gameId) game = g;
    }
    if (game == null) return const [Text('No hay juegos Gold.')];

    final q = _query.toLowerCase();
    final visible = [
      for (final t in _tickets)
        if ((t['status'] == 'rejected') == _showRejected &&
            (q.isEmpty ||
                '${t['name']} ${t['phone']} ${t['code']} '
                        '${goldNumbers(t['numbers'] as List)}'
                    .toLowerCase()
                    .contains(q)))
          t,
    ];
    final activeCount = (game['pending'] ?? 0) + (game['approved'] ?? 0);
    final rejectedCount = game['rejected'] ?? 0;

    return [
      DropdownButtonFormField<int>(
        key: ValueKey('game-$_gameId-${games.length}'),
        initialValue: _gameId,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Juego'),
        items: [
          for (final g in games)
            DropdownMenuItem(
              value: g['id'] as int,
              child: Text(
                'Gold #${g['id']} · ${g['closed'] == true ? 'Cerrado' : 'Activo'}',
              ),
            ),
        ],
        onChanged: (id) {
          setState(() {
            _gameId = id;
            _tickets = const [];
          });
          _load();
        },
      ),
      const SizedBox(height: 10),
      _Totals(game),
      const SizedBox(height: 10),
      TextField(
        decoration: const InputDecoration(
          prefixIcon: Icon(Icons.search),
          hintText: 'Buscar por nombre, celular, código o número',
        ),
        onChanged: (v) => setState(() => _query = v.trim()),
      ),
      const SizedBox(height: 10),
      SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: [
          ButtonSegment(value: false, label: Text('Activos ($activeCount)')),
          ButtonSegment(
            value: true,
            label: Text('Rechazados ($rejectedCount)'),
          ),
        ],
        selected: {_showRejected},
        onSelectionChanged: (s) => setState(() => _showRejected = s.first),
      ),
      if (visible.isEmpty)
        Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: Text(
              _showRejected
                  ? 'No hay reservas rechazadas.'
                  : 'No hay reservas que mostrar.',
            ),
          ),
        ),
      for (final t in visible)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: GoldBox(
            tint: t['won'] == true
                ? goldGreen
                : (t['status'] == 'pending' ? goldOrange : null),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '${t['name']}',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    GoldStatusChip('${t['status']}'),
                    if (t['won'] == true)
                      const Text(
                        '🏆 GANADOR',
                        style: TextStyle(fontWeight: FontWeight.w900),
                      ),
                  ],
                ),
                if (t['won'] == true)
                  for (final line in goldHitLines(t))
                    Text(
                      line,
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                Text(
                  [
                    t['phone'],
                    t['code'],
                  ].where((v) => '$v'.isNotEmpty).join(' · '),
                ),
                const SizedBox(height: 8),
                GoldBalls(t['numbers'] as List, size: 38),
                const SizedBox(height: 8),
                Text(
                  '${goldMoney(t['amount'])}'
                  '${t['paid_with_balance'] == true ? ' (pagó con saldo)' : ''}'
                  ' · Reservó '
                  '${_colombiaTime('${t['created_at']}')}',
                ),
                if (t['status'] == 'pending' && game['closed'] != true) ...[
                  const SizedBox(height: 10),
                  if (game['draw_passed'] == true)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Ya llegó la hora del sorteo: solo se puede rechazar.',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      if (game['draw_passed'] != true)
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: goldGreen,
                            foregroundColor: Colors.white,
                          ),
                          icon: const Icon(Icons.check_rounded),
                          label: const Text('Pagó'),
                          onPressed: _busy
                              ? null
                              : () => _review(t, approve: true),
                        ),
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: goldRed,
                          side: const BorderSide(color: goldRed),
                        ),
                        icon: const Icon(Icons.close_rounded),
                        label: const Text('Rechazar'),
                        onPressed: _busy
                            ? null
                            : () => _review(t, approve: false),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
    ];
  }

  List<Widget> _gamesTab(List<Map<String, dynamic>> games) {
    return [
      Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            icon: const Icon(Icons.table_chart_outlined),
            label: const Text('Reporte Excel'),
            onPressed: () => _report(ReportFormat.excel),
          ),
          OutlinedButton.icon(
            icon: const Icon(Icons.picture_as_pdf_outlined),
            label: const Text('Reporte PDF'),
            onPressed: () => _report(ReportFormat.pdf),
          ),
        ],
      ),
      for (final g in games)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: GoldBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Gold #${g['id']} · '
                  '${g['closed'] == true ? 'Cerrado' : 'Activo'}',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                Text(goldSchedule(g)),
                if (g['closed'] == true)
                  Text(
                    '${goldWinning(g).length > 1 ? 'Números ganadores' : 'Número ganador'}: '
                    '${goldWinningText(g)}\n'
                    'Jugadores ganadores: ${g['winners']}',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                const SizedBox(height: 8),
                _Totals(g),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    if (g['closed'] != true) ...[
                      if (g['draw_passed'] != true)
                        OutlinedButton.icon(
                          icon: const Icon(Icons.event_available_rounded),
                          label: const Text('Programar sorteo'),
                          onPressed: _busy ? null : () => _schedule(g),
                        ),
                      FilledButton.icon(
                        icon: const Icon(Icons.emoji_events_outlined),
                        label: Text(
                          goldPrizes(g).length == 1
                              ? 'Publicar ganador'
                              : 'Publicar ganadores',
                        ),
                        onPressed: _busy || g['pending'] > 0
                            ? null
                            : () => _winner(g),
                      ),
                    ],
                  ],
                ),
                if (g['closed'] != true && g['pending'] > 0)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text(
                      'Para publicar los ganadores, primero resuelve los pagos '
                      'pendientes.',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
              ],
            ),
          ),
        ),
    ];
  }

  /// El servidor guarda en UTC; Colombia es UTC-5 todo el año.
  static String _colombiaTime(String iso) {
    final parsed = DateTime.tryParse(iso);
    if (parsed == null) return iso;
    final d = parsed.toUtc().subtract(const Duration(hours: 5));
    String two(int v) => v.toString().padLeft(2, '0');
    final h12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
    return '${two(d.day)}/${two(d.month)}/${d.year} $h12:${two(d.minute)} '
        '${d.hour < 12 ? 'a. m.' : 'p. m.'}';
  }
}

class _Totals extends StatelessWidget {
  final Map<String, dynamic> game;
  const _Totals(this.game);

  @override
  Widget build(BuildContext context) {
    Widget item(String label, String value) => Chip(
      label: Text(
        '$label: $value',
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
    );
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (var i = 0; i < goldPrizes(game).length; i++)
          item(
            goldPrizes(game).length == 1 ? 'Premio' : goldPlaces[i],
            goldMoney(goldPrizes(game)[i]),
          ),
        item('Pendientes', '${game['pending']}'),
        item('Pagadas', '${game['approved']}'),
        item('Rechazadas', '${game['rejected']}'),
        item('Cobrado', goldMoney(game['collected'])),
        item('Por cobrar', goldMoney(game['to_collect'])),
        if (game['price_per_number'] != null)
          item('Valor por número', goldMoney(game['price_per_number'])),
      ],
    );
  }
}

class _ScheduleDialog extends StatefulWidget {
  final Map<String, dynamic> game;
  final List<Map<String, dynamic>> lotteries;
  const _ScheduleDialog({required this.game, required this.lotteries});

  @override
  State<_ScheduleDialog> createState() => _ScheduleDialogState();
}

class _ScheduleDialogState extends State<_ScheduleDialog> {
  static const _other = 0;
  int? _lottery;
  late final _name = TextEditingController();
  DateTime? _date;
  TimeOfDay? _time;

  @override
  void initState() {
    super.initState();
    final g = widget.game;
    final id = g['lottery_id'] as int?;
    if (widget.lotteries.any((l) => l['id'] == id)) {
      _lottery = id;
    } else if ('${g['lottery'] ?? ''}'.isNotEmpty) {
      _lottery = _other;
      _name.text = '${g['lottery']}';
    }
    _date = DateTime.tryParse('${g['date']}');
    final time = '${g['time']}'.split(':');
    if (time.length == 2) {
      _time = TimeOfDay(hour: int.parse(time[0]), minute: int.parse(time[1]));
    }
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  String _two(int v) => v.toString().padLeft(2, '0');

  bool get _ready =>
      _lottery != null &&
      (_lottery != _other || _name.text.trim().isNotEmpty) &&
      _date != null &&
      _time != null;

  @override
  Widget build(BuildContext context) {
    final date = _date;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text('Programar Gold #${widget.game['id']}'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<int>(
                initialValue: _lottery,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Lotería'),
                items: [
                  for (final l in widget.lotteries)
                    DropdownMenuItem(
                      value: l['id'] as int,
                      child: Text(
                        '${l['name']}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  const DropdownMenuItem(value: _other, child: Text('Otra…')),
                ],
                onChanged: (v) => setState(() => _lottery = v),
              ),
              if (_lottery == _other) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: _name,
                  decoration: const InputDecoration(
                    labelText: 'Nombre de la lotería',
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ],
              const SizedBox(height: 10),
              OutlinedButton.icon(
                icon: const Icon(Icons.calendar_today_rounded),
                label: Text(
                  date == null
                      ? 'Elegir fecha'
                      : '${_two(date.day)}/${_two(date.month)}/${date.year}',
                ),
                onPressed: () async {
                  final now = DateTime.now();
                  final today = DateTime(now.year, now.month, now.day);
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: date != null && !date.isBefore(today)
                        ? date
                        : today,
                    firstDate: today,
                    lastDate: today.add(const Duration(days: 365)),
                  );
                  if (picked != null) setState(() => _date = picked);
                },
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.access_time_rounded),
                label: Text(
                  _time == null ? 'Elegir hora' : formatTimeOfDay12(_time!),
                ),
                onPressed: () async {
                  final picked = await showTimePicker12(
                    context: context,
                    initialTime: _time ?? const TimeOfDay(hour: 21, minute: 0),
                  );
                  if (picked != null) setState(() => _time = picked);
                },
              ),
              const SizedBox(height: 10),
              const Text(
                'A esa hora (de Colombia) se cierran las reservas. Pon una hora '
                'anterior a la publicación del resultado.',
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: _ready
              ? () => Navigator.of(context).pop(<String, dynamic>{
                  'lottery_id': _lottery == _other ? null : _lottery,
                  'lottery_name': _lottery == _other ? _name.text.trim() : '',
                  'date': '${date!.year}-${_two(date.month)}-${_two(date.day)}',
                  'time': '${_two(_time!.hour)}:${_two(_time!.minute)}',
                })
              : null,
          child: const Text('Guardar'),
        ),
      ],
    );
  }
}

/// Un número ganador por cada premio del juego.
class _WinnerDialog extends StatefulWidget {
  final List<int> prizes;
  const _WinnerDialog(this.prizes);

  @override
  State<_WinnerDialog> createState() => _WinnerDialogState();
}

class _WinnerDialogState extends State<_WinnerDialog> {
  late final _fields = [for (final _ in widget.prizes) TextEditingController()];

  @override
  void dispose() {
    for (final c in _fields) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.prizes.length;
    final values = [
      for (final c in _fields)
        if (RegExp(r'^\d{1,2}$').hasMatch(c.text)) int.parse(c.text),
    ];
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(count == 1 ? 'Número ganador' : 'Números ganadores'),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                count == 1
                    ? 'Este juego tiene 1 premio. Escribe el resultado, del 00 '
                          'al 99.'
                    : 'Este juego tiene $count premios. Escribe los $count '
                          'resultados, del 00 al 99. Se publican juntos.',
              ),
              for (var i = 0; i < count; i++)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: TextField(
                    key: ValueKey('gold-winner-$i'),
                    controller: _fields[i],
                    autofocus: i == 0,
                    keyboardType: TextInputType.number,
                    maxLength: 2,
                    decoration: InputDecoration(
                      labelText: count == 1 ? 'Número ganador' : goldPlaces[i],
                      hintText: '00 a 99',
                      counterText: '',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: values.length == count
              ? () => Navigator.of(context).pop(values)
              : null,
          child: const Text('Continuar'),
        ),
      ],
    );
  }
}

/// Valor por número y la cuenta, billetera o llave donde consignan.
class _PaymentForm extends StatefulWidget {
  final Map<String, dynamic>? settings;
  final bool busy;
  final Future<bool> Function(Map<String, dynamic>) onSave;
  const _PaymentForm({
    super.key,
    required this.settings,
    required this.busy,
    required this.onSave,
  });

  @override
  State<_PaymentForm> createState() => _PaymentFormState();
}

class _PaymentFormState extends State<_PaymentForm> {
  final _form = GlobalKey<FormState>();
  late String? _method = widget.settings?['method_type'] as String?;
  late String? _accountType = _text('account_type').isEmpty
      ? null
      : _text('account_type');
  late final _price = TextEditingController(text: _pesos('price_per_number'));
  late final _prizes = [
    for (final key in goldPrizeKeys) TextEditingController(text: _pesos(key)),
  ];
  late final _commission = TextEditingController(
    text: _pesos('referral_commission'),
  );

  String _pesos(String key) {
    final value = widget.settings?[key];
    return value is num ? GoldMoneyFormatter.format(value) : '';
  }

  /// Cuántos premios se dan: 1, 2 o 3.
  late int _count = [
    for (final key in goldPrizeKeys)
      if (widget.settings?[key] != null) key,
  ].length.clamp(1, 3);
  late final _bank = TextEditingController(text: _text('bank_name'));
  late final _wallet = TextEditingController(text: _text('wallet_name'));
  late final _number = TextEditingController(text: _text('account_number'));
  late final _holder = TextEditingController(text: _text('holder_name'));

  String _text(String key) => '${widget.settings?[key] ?? ''}';

  @override
  void dispose() {
    for (final c in [
      _price,
      _commission,
      ..._prizes,
      _bank,
      _wallet,
      _number,
      _holder,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  int? get _priceValue {
    final v = goldParseMoney(_price.text);
    return v != null && v > 0 && v <= 10000000 ? v : null;
  }

  int? _prizeValue(int i) {
    final v = goldParseMoney(_prizes[i].text);
    return v != null && v > 0 && v <= 100000000000 ? v : null;
  }

  /// null: sin comisión (vacío o en cero).
  int? get _commissionValue {
    final v = goldParseMoney(_commission.text);
    return v == null || v == 0 ? null : v;
  }

  String _prizeName(int i) => _count == 1 ? 'Premio' : goldPlaces[i];

  String get _numberLabel => switch (_method) {
    'bank' => 'Número de cuenta',
    'wallet' => 'Número de celular',
    _ => 'Llave',
  };

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    int maxLength = 60,
  }) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextFormField(
      controller: controller,
      maxLength: maxLength,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        counterText: '',
      ),
      validator: (v) => (v ?? '').trim().isEmpty ? 'Falta este dato' : null,
    ),
  );

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    final price = _priceValue!;
    final confirmed = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Guardar estos datos?',
      message:
          'Revisa bien: a $_numberLabel ${_number.text.trim()} (a nombre de '
          '${_holder.text.trim()}) van a consignar los jugadores.\n'
          '${[for (var i = 0; i < _count; i++) '${_prizeName(i)}: ${goldMoney(_prizeValue(i)!)}'].join('\n')}\n'
          'Valor: ${goldMoney(price)} por número, ${goldMoney(price * 5)} en '
          'total.\n'
          'Comisión por referido: '
          '${_commissionValue == null ? 'no se paga' : goldMoney(_commissionValue!)}.',
      okText: 'Guardar',
      icon: Icons.account_balance_wallet_outlined,
    );
    if (!confirmed) return;
    await widget.onSave({
      'price_per_number': price,
      'referral_commission': _commissionValue,
      for (var i = 0; i < goldPrizeKeys.length; i++)
        goldPrizeKeys[i]: i < _count ? _prizeValue(i) : null,
      'method_type': _method,
      'bank_name': _bank.text.trim(),
      'account_type': _accountType,
      'wallet_name': _wallet.text.trim(),
      'account_number': _number.text.trim(),
      'holder_name': _holder.text.trim(),
    });
  }

  @override
  Widget build(BuildContext context) {
    final price = _priceValue;
    return Form(
      key: _form,
      child: GoldBox(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '¿Cuántos premios vas a dar?',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (var n = 1; n <= goldPlaces.length; n++)
                  ChoiceChip(
                    key: ValueKey('gold-count-$n'),
                    label: Text(n == 1 ? '1 premio' : '$n premios'),
                    selected: _count == n,
                    onSelected: (_) => setState(() => _count = n),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Valores en pesos. Es lo que verá el jugador antes de reservar.',
            ),
            for (var i = 0; i < _count; i++)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: TextFormField(
                  key: ValueKey('gold-prize-$i'),
                  controller: _prizes[i],
                  keyboardType: TextInputType.number,
                  inputFormatters: [GoldMoneyFormatter()],
                  decoration: InputDecoration(
                    labelText: _count == 1
                        ? 'Valor del premio'
                        : 'Valor del ${goldPlaces[i]}',
                    prefixText: '\$ ',
                    prefixStyle: TextStyle(
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                    hintText: const ['300.000', '200.000', '100.000'][i],
                    helperText: _prizeValue(i) == null
                        ? null
                        : 'El jugador verá: ${goldMoney(_prizeValue(i)!)}',
                    helperStyle: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                  validator: (_) => _prizeValue(i) == null
                      ? 'Escribe el premio, sin puntos'
                      : null,
                  onChanged: (_) => setState(() {}),
                ),
              ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _price,
              keyboardType: TextInputType.number,
              inputFormatters: [GoldMoneyFormatter()],
              decoration: InputDecoration(
                labelText: 'Valor de cada número (pesos)',
                prefixText: '\$ ',
                prefixStyle: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface,
                ),
                hintText: '1.000',
              ),
              validator: (_) => _priceValue == null
                  ? 'Escribe un valor entero, sin puntos'
                  : null,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 6),
            Text(
              price == null
                  ? 'El jugador paga 5 números.'
                  : 'El jugador pagará ${goldMoney(price * 5)} por sus 5 '
                        'números.',
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            const Text(
              'Si el juego actual ya tiene reservas, los premios y el valor nuevos '
              'se aplican al siguiente. Los datos de pago cambian de inmediato.',
            ),
            const SizedBox(height: 16),
            TextFormField(
              key: const ValueKey('gold-commission'),
              controller: _commission,
              keyboardType: TextInputType.number,
              inputFormatters: [GoldMoneyFormatter()],
              decoration: InputDecoration(
                labelText: 'Comisión por referido (opcional)',
                prefixText: '\$ ',
                prefixStyle: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface,
                ),
                hintText: '5.000',
              ),
              validator: (_) => (_commissionValue ?? 0) > 10000000
                  ? 'Máximo \$10.000.000'
                  : null,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 6),
            Text(
              _commissionValue == null
                  ? 'Vacío: no se paga comisión en Gold.'
                  : 'Quien invitó gana ${goldMoney(_commissionValue!)} por cada '
                        'reserva que apruebes de su referido.',
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            const Text(
              'Se aplica al tocar «Pagó», con el valor que esté guardado en ese '
              'momento.',
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _method,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Tipo de cuenta'),
              items: const [
                DropdownMenuItem(value: 'bank', child: Text('Cuenta bancaria')),
                DropdownMenuItem(
                  value: 'wallet',
                  child: Text(
                    'Billetera de bajo monto',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(value: 'key', child: Text('Llave')),
              ],
              validator: (v) => v == null ? 'Elige una opción' : null,
              onChanged: (v) => setState(() {
                if (v != _method) _number.clear();
                _method = v;
              }),
            ),
            if (_method == 'bank') ...[
              _field(_bank, 'Banco'),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _accountType,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Clase de cuenta'),
                items: const [
                  DropdownMenuItem(value: 'ahorros', child: Text('Ahorros')),
                  DropdownMenuItem(
                    value: 'corriente',
                    child: Text('Corriente'),
                  ),
                ],
                validator: (v) => v == null ? 'Elige una opción' : null,
                onChanged: (v) => _accountType = v,
              ),
            ],
            if (_method == 'wallet')
              _field(_wallet, 'Billetera', hint: 'Nequi, Daviplata…'),
            if (_method != null) ...[
              _field(_number, _numberLabel),
              _field(_holder, 'Nombre del titular', maxLength: 80),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              icon: const Icon(Icons.save_outlined),
              label: const Text('Guardar'),
              onPressed: widget.busy ? null : _save,
            ),
          ],
        ),
      ),
    );
  }
}
