import 'package:base_app/core/utils/time12.dart';
import 'package:base_app/gold/gold_admin_view.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:base_app/core/ui/dialogs.dart' as custom;
import 'package:base_app/core/ui/game_number_text.dart';

/// BottomSheet de Jugadores (estructura similar a Users/Games).
class PlayersBottomSheet extends StatefulWidget {
  /// Carga la lista de jugadores (estructura libre).
  final Future<List<PlayerRow>> Function({String q, String state}) loader;

  /// Devuelve el total en DB (opcional).
  final Future<int> Function({String q, String state})? countLoader;

  /// Elimina TODAS las balotas del jugador en un juego.
  final Future<void> Function(int userId, int gameId)? onDelete;

  /// Abre detalle (opcional).
  final Future<PlayerRow?> Function(int playerId)? onOpen;

  /// Actualiza las balotas del jugador en un juego.
  final Future<List<String>> Function(
    int userId,
    int gameId,
    List<String> numbers,
  )? onUpdateNumbers;

  const PlayersBottomSheet({
    super.key,
    required this.loader,
    this.countLoader,
    this.onDelete,
    this.onOpen,
    this.onUpdateNumbers,
  });

  @override
  State<PlayersBottomSheet> createState() => _PlayersBottomSheetState();
}

class _PlayersBottomSheetState extends State<PlayersBottomSheet> {
  int? _gameFilter; // un juego en concreto; null = todos
  int? _goldGame; // juego Gold que se abre desde la lista general
  List<PlayerRow> _all = [];
  String _q = '';
  String _state = 'active'; // pestaña actual: active / historical
  bool _loading = true;
  int _dbTotal = 0;
  int? _workingId;
  DateTime _now = DateTime.now();
  Timer? _ticker;

  /// Filtro interno por dígitos (null = todos, 3 = solo 3 cifras, 4 = solo 4 cifras)
  int? _digitsFilter;

  @override
  void initState() {
    super.initState();
    scheduleMicrotask(_refresh);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _workingId = null;
    });
    try {
      // pasa state al loader
      final data = await widget.loader(q: _q, state: _state);

      int total;
      if (widget.countLoader != null) {
        // pasa state al countLoader
        total = await widget.countLoader!(q: '', state: _state);
      } else {
        total = data.length;
      }
      if (!mounted) return;
      setState(() {
        _all = data;
        _dbTotal = total;
      });
    } catch (e) {
      if (!mounted) return;
      await custom.AppDialogs.error(
        context: context,
        title: 'Error',
        message: 'No se pudo cargar la lista de jugadores.\n$e',
      );
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  String _prettyError(Object e) {
    final s = e.toString();
    final cleaned = s.startsWith('Exception: ') ? s.substring(11) : s;
    return cleaned.replaceAll(r'\n', '\n').replaceAll(r'\"', '"');
  }

  bool _isLocked(PlayerRow p) {
    try {
      final date = p.playedDate.trim(); // 'YYYY-MM-DD'
      final rawTime = p.playedTime.trim(); // 'HH:MM' o 'HH:MM:SS'
      final t = rawTime.replaceAll(RegExp(r'\s+'), '');
      final parts = t.split(':');
      final h = int.tryParse(parts.isNotEmpty ? parts[0] : '0') ?? 0;
      final m = int.tryParse(parts.length > 1 ? parts[1] : '0') ?? 0;
      final s = int.tryParse(parts.length > 2 ? parts[2] : '0') ?? 0;

      final hh = h.toString().padLeft(2, '0');
      final mm = m.toString().padLeft(2, '0');
      final ss = s.toString().padLeft(2, '0');

      final gameDT = DateTime.parse('$date $hh:$mm:$ss');

      return !_now.isBefore(gameDT);
    } catch (_) {
      return false;
    }
  }

  Future<void> _editNumbers(PlayerRow p, int indexInList) async {
    if (widget.onUpdateNumbers == null) return;

    final formKey = GlobalKey<FormState>();
    final digits = p.digits; // 3 o 4
    final ctrls = p.numbers
        .map((n) => TextEditingController(
              text: n.toString().padLeft(digits, '0'),
            ))
        .toList();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          title: const Text('Editar balotas'),
          content: Form(
            key: formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(ctrls.length, (i) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextFormField(
                    controller: ctrls[i],
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(digits),
                    ],
                    decoration: InputDecoration(
                      labelText: 'Balota ${i + 1}',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    validator: (val) {
                      final v = (val ?? '').trim();
                      if (v.isEmpty) return 'Requerido';
                      if (v.length != digits) {
                        return 'Debe tener $digits dígitos';
                      }
                      final reg = RegExp(r'^\d+$');
                      if (!reg.hasMatch(v)) return 'Sólo dígitos';
                      return null;
                    },
                  ),
                );
              }),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () {
                if (formKey.currentState?.validate() ?? false) {
                  Navigator.pop(ctx, true);
                }
              },
              child: const Text('Guardar'),
            ),
          ],
        );
      },
    );

    if (ok != true || !mounted) return;

    final newNumbers = ctrls
        .map((c) => c.text.trim().padLeft(digits, '0'))
        .toList(growable: false);

    try {
      setState(() => _workingId = p.id);
      final returned = await widget.onUpdateNumbers!(
        p.id,
        p.gameId,
        newNumbers,
      );
      if (!mounted) return;
      setState(() {
        _all[indexInList] = _all[indexInList].copyWith(
          numbers: returned.isNotEmpty ? returned : newNumbers,
        );
        _workingId = null;
      });
      await custom.AppDialogs.success(
        context: context,
        title: 'Actualizado',
        message: 'Las balotas fueron actualizadas.',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _workingId = null);
      final msg = _prettyError(e);
      await custom.AppDialogs.error(
        context: context,
        title: 'Error',
        message: msg,
      );
    }
  }

  Widget _buildDigitsFilterChips() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: [
          _buildDigitsChip(label: 'Todos', value: null),
          const SizedBox(width: 8),
          _buildDigitsChip(label: 'Gold', value: 0),
          const SizedBox(width: 8),
          _buildDigitsChip(label: '2 cifras', value: 2),
          const SizedBox(width: 8),
          _buildDigitsChip(label: '3 cifras', value: 3),
          const SizedBox(width: 8),
          _buildDigitsChip(label: '4 cifras', value: 4),
          const SizedBox(width: 8),
          _buildDigitsChip(label: 'Quinta', value: 5),
        ],
      ),
    );
  }

  Widget _buildDigitsChip({required String label, required int? value}) {
    final selected = _digitsFilter == value;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          color: const Color(0xFF111111),
          fontWeight: FontWeight.w600,
          fontSize: 13,
        ),
      ),
      selected: selected,
      selectedColor: const Color(0xFFD4AF37),
      backgroundColor: const Color(0xFFFFF9E0),
      side: BorderSide(
        color: selected ? const Color(0xFFD4AF37) : const Color(0xFFEAD88A),
      ),
      onSelected: (_) {
        // Al volver de Gold se recarga: allí pudo cambiar algún pago
        final fromGold = _digitsFilter == 0 && value != 0;
        setState(() {
          _digitsFilter = value;
          _gameFilter = null;
          _goldGame = null;
        });
        if (fromGold) _refresh();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // Filtro por texto
    List<PlayerRow> filtered = _q.isEmpty
        ? _all
        : _all.where((p) {
            final q = _q.toLowerCase();
            return p.name.toLowerCase().contains(q) ||
                p.id.toString().contains(_q) ||
                p.code.toLowerCase().contains(q) ||
                p.lotteryName.toLowerCase().contains(q) ||
                p.playedDate.contains(_q) ||
                p.playedTime.contains(_q) ||
                p.numbers.any((n) => n.toString().contains(_q));
          }).toList();

    // Filtro por dígitos (3 / 4) si está seleccionado
    if (_digitsFilter != null) {
      filtered =
          filtered.where((p) => p.digits == _digitsFilter).toList();
    }

    // Filtro por juego: las opciones salen de lo que se está viendo
    final inMode = filtered.length;
    final gameRows = _digitsFilter == null
        ? _all
        : _all.where((p) => p.digits == _digitsFilter).toList();
    final selectedGame = gameRows.any((p) => p.gameId == _gameFilter)
        ? _gameFilter
        : null;
    if (selectedGame != null) {
      filtered = filtered.where((p) => p.gameId == selectedGame).toList();
    }
    final narrowed = _q.isNotEmpty || selectedGame != null || inMode != _all.length;

    return DefaultTabController(
      // tabs Activos / Histórico
      length: 2,
      initialIndex: _state == 'active' ? 0 : 1,
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.85,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (context, controller) => Material(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          child: Column(
            children: [
              const SizedBox(height: 8),
              Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.black12,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Text(
                      _digitsFilter == 0
                          ? 'Jugadores Gold'
                          : narrowed
                          ? 'Jugadores (${filtered.length})'
                          : 'Jugadores (${widget.countLoader != null ? _dbTotal : filtered.length})',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Refrescar',
                      icon: const Icon(Icons.refresh),
                      onPressed: _refresh,
                    ),
                  ],
                ),
              ),

              // TabBar principal: Activos / Histórico
              if (_digitsFilter != 0) Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                child: TabBar(
                  labelColor: const Color(0xFF4A3800),
                  unselectedLabelColor: const Color(0xFF8B7030),
                  indicatorColor: const Color(0xFFD4AF37),
                  dividerColor: const Color(0xFFEAD88A),
                  tabs: const [
                    Tab(text: 'Activos'),
                    Tab(text: 'Histórico'),
                  ],
                  onTap: (i) {
                    final next = (i == 0) ? 'active' : 'historical';
                    if (_state != next) {
                      setState(() {
                        _state = next;
                        // al cambiar de pestaña, quitamos filtro de dígitos
                        // (Gold no depende de la pestaña)
                        _gameFilter = null;
                        if (_digitsFilter != 0) _digitsFilter = null;
                      });
                      _refresh(); // recarga con el nuevo estado
                    }
                  },
                ),
              ),

              // Filtro interno de 3 / 4 cifras solo para "Activos"
              _buildDigitsFilterChips(),
              const SizedBox(height: 4),

              if (_digitsFilter == 0)
                Expanded(
                  child: GoldAdminView(
                    section: GoldSection.players,
                    initialGameId: _goldGame,
                    scrollController: controller,
                  ),
                )
              else ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: PlayerGameFilter(
                  rows: gameRows,
                  value: selectedGame,
                  onChanged: (v) => setState(() => _gameFilter = v),
                ),
              ),

              // Buscador
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  decoration: const InputDecoration(
                    hintText: 'Buscar por nombre, código o número',
                    prefixIcon: Icon(Icons.search),
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (v) => setState(() => _q = v),
                  onSubmitted: (_) => _refresh(),
                ),
              ),
              const SizedBox(height: 8),

              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : filtered.isEmpty
                        ? const Center(child: Text('Sin jugadores'))
                        : ListView.builder(
                            controller: controller,
                            padding:
                                const EdgeInsets.fromLTRB(12, 0, 12, 12),
                            itemCount: filtered.length,
                            itemBuilder: (_, i) {
                              final p = filtered[i];
                              final locked = _isLocked(p);
                              return Card(
                                margin:
                                    const EdgeInsets.symmetric(vertical: 6),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8),
                                  child: ListTile(
                                    isThreeLine: true,
                                    contentPadding:
                                        const EdgeInsets.only(right: 4),
                                    leading:
                                        const Icon(Icons.person_outline),
                                    title: Text(
                                      p.name,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    subtitle: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const SizedBox(height: 4),
                                        Text.rich(
                                          TextSpan(
                                            children: [
                                              const TextSpan(
                                                text: 'Jugador: ',
                                                style: TextStyle(
                                                  fontWeight:
                                                      FontWeight.w600,
                                                ),
                                              ),
                                              TextSpan(text: p.name),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text.rich(
                                          TextSpan(
                                            children: [
                                              const TextSpan(
                                                text: 'Código: ',
                                                style: TextStyle(
                                                  fontWeight:
                                                      FontWeight.w600,
                                                ),
                                              ),
                                              TextSpan(text: p.code),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text.rich(
                                          TextSpan(
                                            children: [
                                              const TextSpan(
                                                text: 'Juego asignado: ',
                                                style: TextStyle(
                                                  fontWeight:
                                                      FontWeight.w600,
                                                ),
                                              ),
                                              TextSpan(
                                                text:
                                                    '${p.gameLabel} · ${p.lotteryName.isEmpty ? 'Por definir' : p.lotteryName}',
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text.rich(
                                          TextSpan(
                                            children: [
                                              const TextSpan(
                                                text: 'Balotas: ',
                                                style: TextStyle(
                                                  fontWeight:
                                                      FontWeight.w600,
                                                ),
                                              ),
                                              gameNumbersSpan(
                                                p.numbers,
                                                p.isGold ? 2 : p.digits,
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Wrap(
                                          spacing: 12,
                                          runSpacing: 2,
                                          children: [
                                            Text.rich(
                                              TextSpan(
                                                children: [
                                                  const TextSpan(
                                                    text: 'Fecha: ',
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                  TextSpan(text: p.playedDate),
                                                ],
                                              ),
                                            ),
                                            Text.rich(
                                              TextSpan(
                                                children: [
                                                  const TextSpan(
                                                    text: 'Hora: ',
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                  TextSpan(text: formatTime12(p.playedTime)),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                        if (p.isGold) ...[
                                          const SizedBox(height: 4),
                                          Text(
                                            'Pago: ${p.goldStatus}',
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                          TextButton.icon(
                                            style: TextButton.styleFrom(
                                              padding: EdgeInsets.zero,
                                            ),
                                            icon: const Icon(
                                              Icons.open_in_new_rounded,
                                              size: 18,
                                            ),
                                            label: const Text(
                                              'Gestionar en Gold',
                                            ),
                                            onPressed: () => setState(() {
                                              _goldGame = -p.gameId;
                                              _digitsFilter = 0;
                                              _gameFilter = null;
                                            }),
                                          ),
                                        ],
                                        if (locked && !p.isGold)
                                          const Padding(
                                            padding: EdgeInsets.only(top: 4),
                                            child: Row(
                                              children: [
                                                Icon(Icons.lock_clock,
                                                    size: 16),
                                                SizedBox(width: 6),
                                                Text(
                                                  'Edición bloqueada',
                                                  style: TextStyle(
                                                    fontWeight:
                                                        FontWeight.w600,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                      ],
                                    ),
                                    // En Gold los pagos se manejan en su vista
                                    trailing: p.isGold ? null : FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          // EDITAR
                                          Builder(
                                            builder: (ctx) {
                                              final canEdit =
                                                  widget.onUpdateNumbers !=
                                                          null &&
                                                      _workingId != p.id &&
                                                      !locked;
                                              return IconButton(
                                                tooltip: locked
                                                    ? 'Edición bloqueada: el juego ya inició'
                                                    : 'Editar',
                                                icon: (_workingId == p.id)
                                                    ? const SizedBox(
                                                        width: 20,
                                                        height: 20,
                                                        child:
                                                            CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                        ),
                                                      )
                                                    : Icon(locked
                                                        ? Icons.lock_clock
                                                        : Icons.edit),
                                                color: canEdit
                                                    ? const Color(0xFFD4AF37)
                                                    : null,
                                                onPressed: !canEdit
                                                    ? null
                                                    : () => _editNumbers(
                                                          p,
                                                          i,
                                                        ),
                                              );
                                            },
                                          ),

                                          // ELIMINAR
                                          IconButton(
                                            tooltip: locked
                                                ? 'Bloqueado'
                                                : 'Eliminar',
                                            icon: (_workingId == p.id)
                                                ? const SizedBox(
                                                    width: 20,
                                                    height: 20,
                                                    child:
                                                        CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                                  )
                                                : const Icon(Icons.delete),
                                            color: Colors.red,
                                            onPressed: (_workingId == p.id ||
                                                    widget.onDelete == null ||
                                                    locked)
                                                ? null
                                                : () async {
                                                    final ctx = context;
                                                    final ok =
                                                        await custom
                                                            .AppDialogs
                                                            .confirm(
                                                      context: ctx,
                                                      title:
                                                          'Eliminar jugador',
                                                      message:
                                                          '¿Deseas eliminar las balotas de "${p.name}" para este juego?\n'
                                                          'Esto no elimina al usuario, solo sus números.',
                                                      okText: 'Sí, eliminar',
                                                      cancelText: 'Cancelar',
                                                      destructive: true,
                                                      icon: Icons
                                                          .delete_forever,
                                                    );
                                                    if (ok != true ||
                                                        !ctx.mounted) {
                                                      return;
                                                    }
                                                    setState(() =>
                                                        _workingId = p.id);
                                                    try {
                                                      await widget.onDelete!(
                                                        p.id,
                                                        p.gameId,
                                                      );
                                                      if (!ctx.mounted) {
                                                        return;
                                                      }
                                                      setState(() {
                                                        _all.removeAt(i);
                                                        _workingId = null;
                                                      });
                                                      await custom
                                                          .AppDialogs
                                                          .success(
                                                        context: ctx,
                                                        title: 'Eliminado',
                                                        message:
                                                            'Se eliminaron las balotas del jugador para este juego.',
                                                      );
                                                    } catch (e) {
                                                      if (!ctx.mounted) {
                                                        return;
                                                      }
                                                      setState(() =>
                                                          _workingId = null);
                                                      await custom
                                                          .AppDialogs
                                                          .error(
                                                        context: ctx,
                                                        title: 'Error',
                                                        message:
                                                            'No se pudo eliminar: $e',
                                                      );
                                                    }
                                                  },
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
              ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class PlayerRow {
  final int id; // user_id
  final String name; // player_name
  final String code; // public_code
  final int gameId; // game_id
  final String lotteryName; // lottery_name
  final String playedDate; // 'YYYY-MM-DD'
  final String playedTime; // 'HH:MM'
  final List<String> numbers; // balotas (como strings)
  final int digits; // 2 a 5 según el juego; 0 = Gold (gameId en negativo)
  final String? goldStatus; // estado del pago en Gold

  bool get isGold => digits == 0;
  String get gameLabel => isGold ? 'Gold #${-gameId}' : 'Juego #$gameId';

  const PlayerRow({
    required this.id,
    required this.name,
    required this.code,
    required this.gameId,
    required this.lotteryName,
    required this.playedDate,
    required this.playedTime,
    required this.numbers,
    this.digits = 3,
    this.goldStatus,
  });

  PlayerRow copyWith({
    int? id,
    String? name,
    String? code,
    int? gameId,
    String? lotteryName,
    String? playedDate,
    String? playedTime,
    List<String>? numbers,
    int? digits,
  }) {
    return PlayerRow(
      id: id ?? this.id,
      name: name ?? this.name,
      code: code ?? this.code,
      gameId: gameId ?? this.gameId,
      lotteryName: lotteryName ?? this.lotteryName,
      playedDate: playedDate ?? this.playedDate,
      playedTime: playedTime ?? this.playedTime,
      numbers: numbers ?? this.numbers,
      digits: digits ?? this.digits,
      goldStatus: goldStatus,
    );
  }
}

/// Lista para ver los jugadores de un solo juego. La usan la app y la web.
class PlayerGameFilter extends StatelessWidget {
  final List<PlayerRow> rows;
  final int? value;
  final ValueChanged<int?> onChanged;
  const PlayerGameFilter({
    super.key,
    required this.rows,
    required this.value,
    required this.onChanged,
  });

  static String mode(int digits) => digits == 0
      ? 'Gold'
      : digits == 5
      ? 'Quinta'
      : '$digits cifras';

  /// Del juego más nuevo al más antiguo: "#125 · 2 cifras · 5 jugadores".
  static List<(int, String)> options(List<PlayerRow> rows) {
    final games = <int, List<PlayerRow>>{};
    for (final p in rows) {
      games.putIfAbsent(p.gameId, () => []).add(p);
    }
    // Del más nuevo al más antiguo; Gold (en negativo) va primero
    final ids = games.keys.toList()
      ..sort((a, b) {
        if ((a < 0) != (b < 0)) return a < 0 ? -1 : 1;
        return b.abs().compareTo(a.abs());
      });
    return [
      for (final id in ids)
        (
          id,
          [
            games[id]!.first.gameLabel,
            if (!games[id]!.first.isGold) mode(games[id]!.first.digits),
            '${games[id]!.length} '
                '${games[id]!.length == 1 ? 'jugador' : 'jugadores'}',
            if (games[id]!.first.lotteryName.isNotEmpty)
              games[id]!.first.lotteryName,
          ].join(' · '),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final games = options(rows);
    Widget item(String text) => Text(text, overflow: TextOverflow.ellipsis);
    return DropdownButtonFormField<int?>(
      key: ValueKey('game-filter-$value-${games.length}-${rows.length}'),
      initialValue: value,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: 'Juego',
        isDense: true,
        border: OutlineInputBorder(),
        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
      items: [
        DropdownMenuItem(
          value: null,
          child: item('Todos los juegos (${games.length})'),
        ),
        for (final (id, label) in games)
          DropdownMenuItem(value: id, child: item(label)),
      ],
      onChanged: onChanged,
    );
  }
}
