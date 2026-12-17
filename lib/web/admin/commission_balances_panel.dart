// Pestaña "Comisión acumulada": cuánto tiene cada persona sin cobrar.
import 'package:flutter/material.dart';

import 'package:base_app/balance/client_balances.dart';

import '../theme/web_palette.dart';
import '../widgets/web_ui.dart';

class CommissionBalancesPanel extends StatefulWidget {
  final ClientBalancesController ctrl;
  const CommissionBalancesPanel({super.key, required this.ctrl});

  @override
  State<CommissionBalancesPanel> createState() =>
      _CommissionBalancesPanelState();
}

class _CommissionBalancesPanelState extends State<CommissionBalancesPanel> {
  ClientBalancesController get c => widget.ctrl;
  late final _search = TextEditingController(text: c.query);

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _reset() {
    _search.clear();
    c.search('');
    c.setFilter(BalanceFilter.all);
  }

  String _money(int v) => v == 0 ? '—' : fmtCop(v);

  Widget _status(ClientBalance p) => p.canWithdraw
      ? const StatusChip(label: 'Puede retirar', color: WebPalette.emerald)
      : p.available > 0
      ? StatusChip(
          label: 'Faltan ${fmtCop(p.missing)}',
          color: WebPalette.amber,
        )
      : const StatusChip(label: 'Sin disponible', color: WebPalette.textMuted);

  Future<void> _detail(ClientBalance p) => showDialog(
    context: context,
    builder: (ctx) => Dialog(
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Material(
          color: const Color(0xFF14141C),
          borderRadius: BorderRadius.circular(20),
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  p.name,
                  style: WebPalette.display(18, weight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text('${p.phone} · ${p.code}', style: WebPalette.body(13)),
                const SizedBox(height: 14),
                for (final (label, value) in [
                  ('Disponible sin cobrar', p.available),
                  ('En retención', p.held),
                  ('Reservada para suscripción', p.reserved),
                  ('En solicitud de retiro', p.withdrawing),
                  ('Total', p.total),
                ])
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(label, style: WebPalette.body(13.5)),
                        ),
                        CellText(
                          _money(value),
                          mono: true,
                          strong: label == 'Total',
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerLeft, child: _status(p)),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('Cerrar'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final t = c.totals;
        return WebPanel(
          title: 'Comisión acumulada en clientes',
          subtitle: t == null
              ? 'Lo que cada persona tiene sin cobrar'
              : '${fmtCop(t.total)} entre ${c.people!.length} '
                    '${c.people!.length == 1 ? 'persona' : 'personas'}',
          icon: Icons.account_balance_wallet_outlined,
          actions: [
            WebIconButton(
              icon: Icons.refresh_rounded,
              tooltip: 'Actualizar',
              onPressed: c.load,
            ),
          ],
          child: _body(t),
        );
      },
    );
  }

  Widget _body(ClientBalance? t) {
    if (c.error != null) {
      return Column(
        children: [
          EmptyState(
            icon: Icons.error_outline_rounded,
            title: 'No se pudo cargar',
            message: c.error,
          ),
          OutlinedButton(onPressed: c.load, child: const Text('Reintentar')),
        ],
      );
    }
    if (t == null) return const TableSkeleton(rows: 5);
    if (c.people!.isEmpty) {
      return const EmptyState(
        icon: Icons.account_balance_wallet_outlined,
        title: 'Nadie tiene comisión por cobrar',
        message: 'Aquí aparecerá cada persona que gane comisión por referidos.',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 28,
          runSpacing: 12,
          children: [
            for (final (label, value) in [
              ('Disponible sin cobrar', t.available),
              ('En retención', t.held),
              ('Reservada', t.reserved),
              ('En retiro', t.withdrawing),
            ])
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: WebPalette.body(12.5)),
                  Text(
                    fmtCop(value),
                    style: WebPalette.display(18, weight: FontWeight.w700),
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 18),
        LayoutBuilder(
          builder: (context, box) {
            final narrow = box.maxWidth < 620;
            final search = WebSearchField(
              controller: _search,
              hint: 'Buscar por nombre, teléfono o código',
              onChanged: c.search,
            );
            final sort = PopupMenuButton<BalanceSort>(
              tooltip: 'Ordenar',
              onSelected: c.setSort,
              itemBuilder: (_) => [
                for (final s in BalanceSort.values)
                  CheckedPopupMenuItem(
                    value: s,
                    checked: s == c.sort,
                    child: Text(s.label),
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.swap_vert_rounded,
                      size: 18,
                      color: WebPalette.goldLight,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Orden: ${c.sort.label}',
                      style: WebPalette.body(13.5, color: WebPalette.text),
                    ),
                  ],
                ),
              ),
            );
            return narrow
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [search, sort],
                  )
                : Row(
                    children: [
                      Expanded(child: search),
                      const SizedBox(width: 16),
                      sort,
                    ],
                  );
          },
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final f in BalanceFilter.values)
              ChoiceChip(
                label: Text(
                  '${f.label} (${c.people!.where(f.matches).length})',
                ),
                selected: c.filter == f,
                onSelected: (_) => c.setFilter(f),
              ),
          ],
        ),
        const SizedBox(height: 14),
        if (c.results.isEmpty) ...[
          const EmptyState(
            icon: Icons.search_off_rounded,
            title: 'Nadie coincide con la búsqueda o el filtro',
          ),
          Center(
            child: OutlinedButton(
              onPressed: _reset,
              child: const Text('Quitar filtros'),
            ),
          ),
        ] else ...[
          _table(),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(c.range, style: WebPalette.body(13)),
                ),
              ),
              if (c.pageCount > 1) ...[
                IconButton(
                  tooltip: 'Página anterior',
                  icon: const Icon(Icons.chevron_left_rounded),
                  onPressed: c.page == 0 ? null : () => c.goTo(c.page - 1),
                ),
                Text(
                  '${c.page + 1} / ${c.pageCount}',
                  style: WebPalette.body(13, color: WebPalette.text),
                ),
                IconButton(
                  tooltip: 'Página siguiente',
                  icon: const Icon(Icons.chevron_right_rounded),
                  onPressed: c.page >= c.pageCount - 1
                      ? null
                      : () => c.goTo(c.page + 1),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _table() => LayoutBuilder(
    builder: (context, box) {
      // En pantallas angostas quedan nombre, disponible, total y estado; el
      // resto se ve al tocar la persona.
      final wide = box.maxWidth >= 920;
      final mobile = box.maxWidth < 760;
      Widget money(int v, {bool strong = false}) =>
          CellText(_money(v), mono: true, strong: strong);
      return WebTable<ClientBalance>(
        rows: c.pageItems,
        onRowTap: _detail,
        mobileTitle: (p) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              p.name,
              style: WebPalette.display(15, weight: FontWeight.w700),
            ),
            Text('${p.phone} · ${p.code}', style: WebPalette.body(12.5)),
          ],
        ),
        columns: [
          if (!mobile)
            WebColumn(
              'Persona',
              (p) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  CellText(p.name, strong: true),
                  Text('${p.phone} · ${p.code}', style: WebPalette.body(12)),
                ],
              ),
              flex: 4,
            ),
          WebColumn(
            'Disponible',
            (p) => money(p.available),
            flex: 2,
            numeric: true,
          ),
          if (wide) ...[
            WebColumn(
              'Retención',
              (p) => money(p.held),
              flex: 2,
              numeric: true,
            ),
            WebColumn(
              'Reservada',
              (p) => money(p.reserved),
              flex: 2,
              numeric: true,
            ),
            WebColumn(
              'En retiro',
              (p) => money(p.withdrawing),
              flex: 2,
              numeric: true,
            ),
          ],
          WebColumn(
            'Total',
            (p) => money(p.total, strong: true),
            flex: 2,
            numeric: true,
          ),
          WebColumn('Estado', _status, flex: 3, numeric: true),
        ],
      );
    },
  );
}
