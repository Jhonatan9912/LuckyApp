// Campana del administrador: lo que está esperando que él haga algo. La usan el
// panel web y la app.
import 'dart:async';

import 'package:flutter/material.dart';

import 'package:base_app/gold/gold_api.dart';

enum AlertKind {
  withdrawal(
    'withdrawal',
    'Retiros',
    'Pide retirar comisión',
    Icons.payments_outlined,
  ),
  plan(
    'plan',
    'Planes',
    'Pide suscripción con saldo',
    Icons.workspace_premium_outlined,
  ),
  gold(
    'gold',
    'Gold',
    'Reserva Gold pendiente de pago',
    Icons.confirmation_number_outlined,
  );

  final String code;
  final String group;
  final String title;
  final IconData icon;
  const AlertKind(this.code, this.group, this.title, this.icon);
}

class AdminAlert {
  final AlertKind kind;
  final int id;
  final int? gameId;
  final String name;
  final String phone;
  final int amount;
  final String? plan;
  final DateTime? createdAt;

  AdminAlert.fromJson(Map<String, dynamic> j)
    : kind = AlertKind.values.firstWhere((k) => k.code == j['kind']),
      id = (j['id'] as num).toInt(),
      gameId = (j['game_id'] as num?)?.toInt(),
      name = '${j['name'] ?? ''}',
      phone = '${j['phone'] ?? ''}',
      amount = (j['amount'] as num?)?.toInt() ?? 0,
      plan = j['plan'] as String?,
      createdAt = DateTime.tryParse('${j['created_at'] ?? ''}')?.toLocal();

  String get detail => [
    goldMoney(amount),
    if (plan != null) plan!,
    if (gameId != null) 'Juego #$gameId',
  ].join(' · ');

  String ago([DateTime? now]) {
    final at = createdAt;
    if (at == null) return '';
    final d = (now ?? DateTime.now()).difference(at);
    if (d.inMinutes < 1) return 'ahora';
    if (d.inMinutes < 60) return 'hace ${d.inMinutes} min';
    if (d.inHours < 24) return 'hace ${d.inHours} h';
    return d.inDays == 1
        ? 'hace 1 día'
        : 'hace ${d.inDays} días';
  }
}

class AdminAlertsController extends ChangeNotifier {
  final GoldApi _api;
  AdminAlertsController([GoldApi? api]) : _api = api ?? GoldApi();

  List<AdminAlert>? items;
  Map<AlertKind, int> counts = const {};
  int total = 0;
  String? error;
  Timer? _timer;
  bool _disposed = false;

  /// Consulta ahora y vuelve a consultar cada 30 segundos.
  void start() {
    load();
    _timer ??= Timer.periodic(const Duration(seconds: 30), (_) => load());
  }

  Future<void> load() async {
    try {
      final data = Map<String, dynamic>.from(
        (await _api.request('GET', '/admin/pending'))['data'] as Map,
      );
      items = [
        for (final r in data['items'] as List)
          AdminAlert.fromJson(Map<String, dynamic>.from(r as Map)),
      ];
      final c = Map<String, dynamic>.from(data['counts'] as Map);
      counts = {
        for (final k in AlertKind.values) k: (c[k.code] as num?)?.toInt() ?? 0,
      };
      total = (data['total'] as num).toInt();
      error = null;
    } catch (e) {
      // Un corte momentáneo no borra lo que ya se mostraba
      error = e is GoldException ? e.message : 'No se pudo cargar.';
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

class AdminBell extends StatelessWidget {
  final AdminAlertsController ctrl;
  final VoidCallback onPressed;
  const AdminBell({super.key, required this.ctrl, required this.onPressed});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: ctrl,
    builder: (context, _) {
      final n = ctrl.total;
      return IconButton(
        tooltip: n == 0 ? 'Avisos: nada pendiente' : 'Avisos: $n pendientes',
        onPressed: onPressed,
        icon: Badge(
          isLabelVisible: n > 0,
          backgroundColor: const Color(0xFFC62828),
          textColor: Colors.white,
          label: Text(n > 99 ? '99+' : '$n'),
          child: Icon(
            n > 0
                ? Icons.notifications_active_rounded
                : Icons.notifications_none_rounded,
            color: const Color(0xFFD4AF37),
          ),
        ),
      );
    },
  );
}

/// La lista de pendientes, con filtro por tipo. Ocupa el alto que le den y se
/// desplaza por dentro.
class AdminAlertsView extends StatefulWidget {
  final AdminAlertsController ctrl;
  final ValueChanged<AdminAlert> onOpen;
  const AdminAlertsView({super.key, required this.ctrl, required this.onOpen});

  @override
  State<AdminAlertsView> createState() => _AdminAlertsViewState();
}

class _AdminAlertsViewState extends State<AdminAlertsView> {
  AlertKind? _filter;

  AdminAlertsController get c => widget.ctrl;

  Widget _message(IconData icon, String text, [Widget? action]) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40),
          const SizedBox(height: 10),
          Text(text, textAlign: TextAlign.center),
          if (action != null) ...[const SizedBox(height: 12), action],
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final all = c.items;
      if (all == null) {
        return c.error == null
            ? const Center(child: CircularProgressIndicator())
            : _message(
                Icons.error_outline_rounded,
                c.error!,
                OutlinedButton(
                  onPressed: c.load,
                  child: const Text('Reintentar'),
                ),
              );
      }
      if (all.isEmpty) {
        return _message(
          Icons.task_alt_rounded,
          'No hay nada pendiente.\nAquí aparecerán los retiros, las suscripciones '
          'pedidas con saldo y las reservas Gold por aprobar.',
        );
      }
      final shown = _filter == null
          ? all
          : [
              for (final a in all)
                if (a.kind == _filter) a,
            ];
      final expected = _filter == null ? c.total : c.counts[_filter] ?? 0;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (c.error != null)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Text('Sin conexión: se muestra lo último que se cargó.'),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  label: Text('Todos (${c.total})'),
                  selected: _filter == null,
                  onSelected: (_) => setState(() => _filter = null),
                ),
                for (final k in AlertKind.values)
                  ChoiceChip(
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    label: Text('${k.group} (${c.counts[k] ?? 0})'),
                    selected: _filter == k,
                    onSelected: (_) => setState(() => _filter = k),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: RefreshIndicator(
              onRefresh: c.load,
              child: ListView.separated(
                physics: const AlwaysScrollableScrollPhysics(),
                itemCount: shown.length + 1,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, i) {
                  if (i == shown.length) {
                    final text = shown.isEmpty
                        ? 'Nada pendiente de este tipo.'
                        : shown.length < expected
                        ? 'Mostrando los ${shown.length} más recientes de $expected.'
                        : '';
                    return Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(text, textAlign: TextAlign.center),
                    );
                  }
                  final a = shown[i];
                  return ListTile(
                    leading: Icon(a.kind.icon),
                    title: Text(
                      a.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text('${a.kind.title}\n${a.detail} · ${a.ago()}'),
                    isThreeLine: true,
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => widget.onOpen(a),
                  );
                },
              ),
            ),
          ),
        ],
      );
    },
  );
}
