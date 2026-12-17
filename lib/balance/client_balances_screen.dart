// En la app: un resumen compacto en Referidos y, al tocarlo, la pantalla
// completa. Así las listas largas no empujan el resto hacia abajo.
import 'package:flutter/material.dart';

import 'package:base_app/gold/gold_api.dart';
import 'package:base_app/gold/gold_widgets.dart';

import 'balance_cards.dart';
import 'client_balances.dart';

class ReferralMoneyShortcuts extends StatefulWidget {
  const ReferralMoneyShortcuts({super.key});

  @override
  State<ReferralMoneyShortcuts> createState() => _ReferralMoneyShortcutsState();
}

class _ReferralMoneyShortcutsState extends State<ReferralMoneyShortcuts> {
  final _c = ClientBalancesController();

  @override
  void initState() {
    super.initState();
    _c.load();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Future<void> _open(Widget screen) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));
    await _c.load();
  }

  Widget _row(IconData icon, String title, String detail, Widget screen) =>
      Card(
        margin: const EdgeInsets.only(bottom: 8),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: Icon(icon, color: goldAccent),
          title: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          subtitle: Text(detail),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => _open(screen),
        ),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _c,
    builder: (context, _) {
      final t = _c.totals;
      final n = _c.people?.length ?? 0;
      final plans = _c.pendingPlans;
      return Column(
        children: [
          _row(
            Icons.account_balance_wallet_outlined,
            'Comisión acumulada en clientes',
            _c.error != null
                ? 'No se pudo cargar. Toca para reintentar.'
                : t == null
                ? 'Cargando…'
                : '${goldMoney(t.total)} · $n ${n == 1 ? 'persona' : 'personas'}',
            const ClientBalancesScreen(),
          ),
          _row(
            Icons.workspace_premium_outlined,
            'Suscripciones pedidas con saldo',
            plans == 0 ? 'Sin solicitudes pendientes' : '$plans por revisar',
            Scaffold(
              appBar: AppBar(title: const Text('Suscripciones con saldo')),
              body: const SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: BalanceRequestsCard(),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class ClientBalancesScreen extends StatefulWidget {
  const ClientBalancesScreen({super.key});

  @override
  State<ClientBalancesScreen> createState() => _ClientBalancesScreenState();
}

class _ClientBalancesScreenState extends State<ClientBalancesScreen> {
  final _c = ClientBalancesController();
  final _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    _c.load();
  }

  @override
  void dispose() {
    _search.dispose();
    _c.dispose();
    super.dispose();
  }

  void _reset() {
    _search.clear();
    _c.search('');
    _c.setFilter(BalanceFilter.all);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Comisión acumulada'),
      actions: [
        PopupMenuButton<BalanceSort>(
          tooltip: 'Ordenar',
          icon: const Icon(Icons.swap_vert_rounded),
          onSelected: _c.setSort,
          itemBuilder: (_) => [
            for (final s in BalanceSort.values)
              CheckedPopupMenuItem(
                value: s,
                checked: s == _c.sort,
                child: Text(s.label),
              ),
          ],
        ),
      ],
    ),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: _c,
        builder: (context, _) => RefreshIndicator(
          onRefresh: _c.load,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: _body(),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _message(String text, String action, VoidCallback onTap) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Text(text, textAlign: TextAlign.center),
      const SizedBox(height: 12),
      Center(
        child: OutlinedButton(onPressed: onTap, child: Text(action)),
      ),
    ],
  );

  Widget _body() {
    if (_c.error != null) return _message(_c.error!, 'Reintentar', _c.load);
    final t = _c.totals;
    if (t == null) return const Center(child: CircularProgressIndicator());
    if (_c.people!.isEmpty) {
      return _message(
        'Nadie tiene comisión por cobrar. Aquí aparecerá cada persona que gane '
            'comisión por referidos.',
        'Actualizar',
        _c.load,
      );
    }
    final results = _c.results;
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: results.length + 1,
      itemBuilder: (context, i) =>
          i == 0 ? _header(t, results.length) : _person(results[i - 1]),
    );
  }

  Widget _header(ClientBalance t, int shown) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      GoldBox(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Total sin cobrar (${_c.people!.length} personas)'),
            Text(
              goldMoney(t.total),
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            _line('Disponible sin cobrar', t.available),
            _line('En retención', t.held),
            _line('Reservada para suscripción', t.reserved),
            _line('En solicitud de retiro', t.withdrawing),
          ],
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _search,
        onChanged: _c.search,
        decoration: const InputDecoration(
          labelText: 'Buscar por nombre, teléfono o código',
          prefixIcon: Icon(Icons.search_rounded),
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 8),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final f in BalanceFilter.values)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(
                    '${f.label} (${_c.people!.where(f.matches).length})',
                  ),
                  selected: _c.filter == f,
                  onSelected: (_) => _c.setFilter(f),
                ),
              ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text('$shown de ${_c.people!.length} · ${_c.sort.label}'),
      ),
      if (shown == 0) ...[
        const Text(
          'Nadie coincide con la búsqueda o el filtro.',
          textAlign: TextAlign.center,
        ),
        TextButton(onPressed: _reset, child: const Text('Quitar filtros')),
      ],
    ],
  );

  Widget _line(String label, int value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      children: [
        Expanded(child: Text(label)),
        Text(
          goldMoney(value),
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ],
    ),
  );

  Widget _person(ClientBalance p) => Card(
    key: ValueKey(p.code),
    margin: const EdgeInsets.only(bottom: 8),
    clipBehavior: Clip.antiAlias,
    child: ExpansionTile(
      shape: const Border(),
      title: Row(
        children: [
          Expanded(
            child: Text(
              p.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            goldMoney(p.total),
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ],
      ),
      subtitle: Text(
        p.canWithdraw
            ? 'Puede retirar'
            : p.available > 0
            ? 'Faltan ${goldMoney(p.missing)} para retirar'
            : 'Sin saldo disponible',
        style: TextStyle(
          color: p.canWithdraw ? goldGreen : goldOrange,
          fontWeight: FontWeight.w600,
        ),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('${p.phone} · ${p.code}'),
        const SizedBox(height: 6),
        _line('Disponible sin cobrar', p.available),
        _line('En retención', p.held),
        _line('Reservada para suscripción', p.reserved),
        _line('En solicitud de retiro', p.withdrawing),
      ],
    ),
  );
}
