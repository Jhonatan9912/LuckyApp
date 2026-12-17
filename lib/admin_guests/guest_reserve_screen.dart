// El administrador reserva números para una persona que no tiene cuenta.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/gold/gold_api.dart';
import 'package:base_app/gold/gold_widgets.dart';
import 'package:base_app/modes/play_modes.dart';

import 'guest_api.dart';

const _gold = 0;

class GuestReserveScreen extends StatefulWidget {
  final String name;
  final String phone;
  final String note;
  final GuestApi? api;

  /// Dentro del panel web: sin barra propia, queda junto al menú lateral.
  final bool embedded;
  const GuestReserveScreen({
    super.key,
    this.embedded = false,
    this.name = '',
    this.phone = '',
    this.note = '',
    this.api,
  });

  @override
  State<GuestReserveScreen> createState() => _GuestReserveScreenState();
}

class _GuestReserveScreenState extends State<GuestReserveScreen> {
  late final GuestApi _api = widget.api ?? GuestApi();
  late final _name = TextEditingController(text: widget.name);
  late final _phone = TextEditingController(text: widget.phone);
  late final _note = TextEditingController(text: widget.note);
  late bool _showNote = widget.note.isNotEmpty;
  final _numbers = List.generate(5, (_) => TextEditingController());

  List<Map<String, dynamic>> _clients = const [];
  int _mode = 2;
  Map<String, dynamic>? _goldState;
  final Set<int> _selected = {};
  bool? _paid;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _request = 0; // solo cuenta la respuesta del último cambio de modalidad

  @override
  void initState() {
    super.initState();
    _loadClients();
    _start();
  }

  /// Arranca en una modalidad abierta: en las bloqueadas no se puede reservar.
  Future<void> _start() async {
    await PlayModes.refresh();
    if (!mounted) return;
    final closed = PlayModes.closed.value;
    if (closed.contains(_mode)) {
      _mode = const [
        2,
        3,
        4,
        5,
        _gold,
      ].firstWhere((m) => !closed.contains(m), orElse: () => _mode);
    }
    await _loadMode();
  }

  @override
  void dispose() {
    for (final c in [_name, _phone, _note, ..._numbers]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadClients() async {
    try {
      final list = await _api.guests();
      if (mounted) setState(() => _clients = list);
    } catch (_) {
      // Sin la lista se puede escribir el cliente a mano
    }
  }

  Future<void> _loadMode() async {
    final request = ++_request;
    final mode = _mode;
    setState(() {
      _loading = true;
      _error = null;
      _goldState = null;
      _selected.clear();
      _paid = null;
      for (final c in _numbers) {
        c.clear();
      }
    });
    try {
      if (mode == _gold) {
        final state = await _api.goldState();
        if (!mounted || request != _request) return;
        setState(() {
          _goldState = state;
          if (_accepting) _selected.addAll(_board('required'));
        });
      } else {
        final numbers = await _api.suggest(mode);
        if (!mounted || request != _request) return;
        for (var i = 0; i < 5; i++) {
          _numbers[i].text = '${numbers[i]}'.padLeft(mode, '0');
        }
      }
    } catch (e) {
      if (mounted && request == _request) setState(() => _error = '$e');
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  bool get _accepting =>
      _goldState?['configured'] == true &&
      (_goldState?['game'] as Map?)?['accepting'] == true;

  Set<int> _board(String key) => {
    for (final n in ((_goldState?['board'] as Map?)?[key] as List? ?? const []))
      (n as num).toInt(),
  };

  void _toggle(int n) {
    if (_board('required').contains(n)) return; // obligatorios de la vuelta
    setState(() {
      if (!_selected.remove(n) && _selected.length < 5) _selected.add(n);
    });
  }

  /// Rellena los datos de alguien a quien ya se le reservó.
  Future<void> _chooseClient() async {
    final theme = Theme.of(context);
    final c = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => Theme(
        data: theme,
        child: SimpleDialog(
          title: const Text('Mis clientes sin cuenta'),
          children: [
            for (final c in _clients)
              SimpleDialogOption(
                onPressed: () => Navigator.of(ctx).pop(c),
                child: Text('${c['name']} · ${c['phone']}'),
              ),
          ],
        ),
      ),
    );
    if (c == null || !mounted) return;
    setState(() {
      _name.text = '${c['name']}';
      _phone.text = '${c['phone']}';
      _note.text = '${c['note']}';
      _showNote = _note.text.isNotEmpty;
    });
  }

  Future<void> _warn(String message) =>
      AppDialogs.error(context: context, title: 'Falta algo', message: message);

  Future<void> _reserve() async {
    final name = _name.text.trim();
    final phone = _phone.text.trim();
    if (name.length < 2) return _warn('Escribe el nombre del cliente.');
    if (phone.length < 7) return _warn('Escribe el teléfono del cliente.');

    final mode = _mode;
    List<int> numbers;
    if (mode == _gold) {
      if (_selected.length != 5) return _warn('Escoge 5 números.');
      if (_paid == null) {
        return _warn('Indica si ya pagó o lo apruebas después.');
      }
      numbers = _selected.toList()..sort();
    } else {
      if (_numbers.any((c) => c.text.length != mode)) {
        return _warn('Cada número debe tener $mode cifras.');
      }
      numbers = [for (final c in _numbers) int.parse(c.text)];
      if (numbers.toSet().length != 5) {
        return _warn('Los 5 números deben ser distintos.');
      }
    }
    final shown = numbers
        .map((n) => '$n'.padLeft(mode == _gold ? 2 : mode, '0'))
        .join(' · ');
    final label = mode == _gold
        ? 'Gold (${_paid! ? 'ya pagó' : 'aprobar después'})'
        : '$mode cifras';
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: '¿Reservar para $name?',
      message: '$label\n$shown\nTeléfono: $phone',
      okText: 'Sí, reservar',
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    final client = {'name': name, 'phone': phone, 'note': _note.text.trim()};
    try {
      if (mode == _gold) {
        await _api.reserveGold(
          client,
          numbers,
          paid: _paid!,
          total: (_goldState!['total'] as num).toInt(),
          prizes: goldPrizes(_goldState!),
        );
      } else {
        await _api.reserveDigits(client, mode, numbers);
      }
      if (!mounted) return;
      await AppDialogs.success(
        context: context,
        title: 'Reservado',
        message: '$name quedó con $shown en $label.',
      );
      if (!mounted) return;
      _loadClients();
      _loadMode();
    } catch (e) {
      if (!mounted) return;
      await AppDialogs.error(
        context: context,
        title: 'No se pudo reservar',
        message: '$e',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    const gap = SizedBox(height: 14);
    final content = SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Para alguien sin cuenta. Antes de guardar sus datos, cuéntale '
                'para qué son y pídele autorización.',
                style: text.bodyMedium,
              ),
              gap,
              Text('Escribe los datos del cliente', style: text.titleMedium),
              gap,
              TextField(
                controller: _name,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(labelText: 'Nombre'),
              ),
              gap,
              TextField(
                controller: _phone,
                keyboardType: TextInputType.phone,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(15),
                ],
                decoration: const InputDecoration(
                  labelText: 'Número de teléfono',
                ),
              ),
              gap,
              if (_showNote)
                TextField(
                  controller: _note,
                  minLines: 2,
                  maxLines: 6,
                  maxLength: 500,
                  decoration: const InputDecoration(
                    labelText: 'Nota sobre el cliente',
                  ),
                )
              else
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.sticky_note_2_outlined),
                    label: const Text('Nota'),
                    onPressed: () => setState(() => _showNote = true),
                  ),
                ),
              if (_clients.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.history_rounded),
                    label: const Text(
                      '¿Ya le reservaste antes? Búscalo en tu lista',
                    ),
                    onPressed: _busy ? null : _chooseClient,
                  ),
                ),
              gap,
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (mode, label) in const [
                    (2, '2 cifras'),
                    (3, '3 cifras'),
                    (4, '4 cifras'),
                    (5, 'Quinta'),
                    (_gold, 'Gold'),
                  ])
                    ChoiceChip(
                      label: Text(label),
                      avatar: PlayModes.closed.value.contains(mode)
                          ? const Icon(Icons.lock_outline, size: 16)
                          : null,
                      selected: _mode == mode,
                      onSelected: _busy || PlayModes.closed.value.contains(mode)
                          ? null
                          : (_) {
                              setState(() => _mode = mode);
                              _loadMode();
                            },
                    ),
                ],
              ),
              gap,
              if (_loading)
                const Center(child: CircularProgressIndicator())
              else if (_error != null) ...[
                GoldBox(child: Text(_error!)),
                TextButton(
                  onPressed: _loadMode,
                  child: const Text('Reintentar'),
                ),
              ] else if (_mode == _gold)
                ..._goldSection(text)
              else
                ..._digitsSection(text),
            ],
          ),
        ),
      ),
    );
    if (widget.embedded) {
      return Material(type: MaterialType.transparency, child: content);
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Reservar para un cliente')),
      body: content,
    );
  }

  Widget _reserveButton(String label) => FilledButton.icon(
    style: FilledButton.styleFrom(
      backgroundColor: goldAccent,
      foregroundColor: const Color(0xFF1A1300),
      minimumSize: const Size.fromHeight(52),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
    ),
    icon: const Icon(Icons.check_rounded),
    label: Text(label),
    onPressed: _busy ? null : _reserve,
  );

  List<Widget> _digitsSection(TextTheme text) => [
    Text(
      'El sistema propone 5 números. Puedes escribir encima el que pida el '
      'cliente, si está libre.',
      style: text.bodyMedium,
    ),
    const SizedBox(height: 10),
    Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        for (var i = 0; i < 5; i++)
          SizedBox(
            width: 110,
            child: TextField(
              controller: _numbers[i],
              textAlign: TextAlign.center,
              keyboardType: TextInputType.number,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(_mode),
              ],
              decoration: InputDecoration(labelText: 'Número ${i + 1}'),
            ),
          ),
      ],
    ),
    const SizedBox(height: 10),
    Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.casino_outlined),
        label: const Text('Proponer otros'),
        onPressed: _busy ? null : _loadMode,
      ),
    ),
    const SizedBox(height: 14),
    _reserveButton('Reservar números'),
  ];

  List<Widget> _goldSection(TextTheme text) {
    final state = _goldState!;
    if (state['configured'] != true) {
      return const [
        GoldBox(child: Text('Configura primero Gold (premios, valor y pago).')),
      ];
    }
    if (!_accepting) {
      return [
        GoldBox(
          child: Text(
            state['mode_closed'] as String? ??
                'Las reservas de este juego ya cerraron porque llegó la hora '
                    'del sorteo.',
          ),
        ),
      ];
    }
    return [
      Text(
        'Escoge 5 números (${_selected.length}/5) · Valor: '
        '${goldMoney(state['total'] as num)}',
        style: text.titleSmall,
      ),
      if (_board('required').isNotEmpty)
        Text(
          'Los de borde grueso son obligatorios para completar la vuelta.',
          style: text.bodySmall,
        ),
      const SizedBox(height: 10),
      GoldNumberGrid(
        available: _board('available'),
        required: _board('required'),
        selected: _selected,
        onTap: _toggle,
      ),
      const SizedBox(height: 14),
      Text('Pago', style: text.titleSmall),
      const SizedBox(height: 6),
      Wrap(
        spacing: 8,
        children: [
          ChoiceChip(
            label: const Text('Ya pagó'),
            selected: _paid == true,
            onSelected: (_) => setState(() => _paid = true),
          ),
          ChoiceChip(
            label: const Text('Aprobar después'),
            selected: _paid == false,
            onSelected: (_) => setState(() => _paid = false),
          ),
        ],
      ),
      if (_paid == false)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            'Queda en Jugadores → Gold como pendiente. Apruébalo cuando '
            'quieras, antes de la hora del sorteo.',
            style: text.bodySmall,
          ),
        ),
      const SizedBox(height: 14),
      _reserveButton('Reservar Gold'),
    ];
  }
}
