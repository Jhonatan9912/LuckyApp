// Comisión acumulada en clientes: datos, búsqueda, filtros, orden y páginas.
// Lo usan la tabla de la web y la pantalla de la app.
import 'package:flutter/foundation.dart';

import 'balance_api.dart';

const minWithdrawalCop = 100000;

/// Cambia cuando se revisa una solicitud: hay que volver a consultar.
final balancesChanged = ValueNotifier<int>(0);

class ClientBalance {
  final String name, phone, code;
  final int available, held, reserved, withdrawing, total;

  ClientBalance(Map<String, dynamic> j)
    : name = '${j['name']}',
      phone = '${j['phone']}',
      code = '${j['code']}',
      available = (j['available'] as num).toInt(),
      held = (j['held'] as num).toInt(),
      reserved = (j['reserved'] as num).toInt(),
      withdrawing = (j['withdrawing'] as num).toInt(),
      total = (j['total'] as num).toInt();

  bool get canWithdraw => available >= minWithdrawalCop;
  int get missing => minWithdrawalCop - available;
}

enum BalanceFilter {
  all('Todos'),
  canWithdraw('Pueden retirar'),
  below('No llegan al mínimo'),
  held('En retención'),
  reserved('Reservada'),
  withdrawing('En retiro');

  final String label;
  const BalanceFilter(this.label);

  bool matches(ClientBalance p) => switch (this) {
    all => true,
    canWithdraw => p.canWithdraw,
    below => p.available > 0 && !p.canWithdraw,
    held => p.held > 0,
    reserved => p.reserved > 0,
    withdrawing => p.withdrawing > 0,
  };
}

enum BalanceSort {
  total('Mayor total'),
  available('Mayor disponible'),
  name('Nombre A–Z');

  final String label;
  const BalanceSort(this.label);
}

class ClientBalancesController extends ChangeNotifier {
  static const pageSize = 10;
  final BalanceApi _api;

  List<ClientBalance>? people;
  ClientBalance? totals;
  int pendingPlans = 0;
  String? error;

  String query = '';
  BalanceFilter filter = BalanceFilter.all;
  BalanceSort sort = BalanceSort.total;
  int _page = 0;
  bool _disposed = false;

  ClientBalancesController([BalanceApi? api]) : _api = api ?? BalanceApi() {
    balancesChanged.addListener(load);
  }

  @override
  void dispose() {
    _disposed = true;
    balancesChanged.removeListener(load);
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    try {
      final data = await _api.clientBalances();
      people = [
        for (final p in data['people'] as List)
          ClientBalance(Map<String, dynamic>.from(p as Map)),
      ];
      totals = ClientBalance(Map<String, dynamic>.from(data['totals'] as Map));
      pendingPlans = (await _api.pending()).length;
      error = null;
    } catch (e) {
      error = '$e';
    }
    _notify();
  }

  void search(String value) {
    query = value.trim().toLowerCase();
    _page = 0;
    _notify();
  }

  void setFilter(BalanceFilter value) {
    filter = value;
    _page = 0;
    _notify();
  }

  void setSort(BalanceSort value) {
    sort = value;
    _page = 0;
    _notify();
  }

  List<ClientBalance> get results {
    final list = [
      for (final p in people ?? const <ClientBalance>[])
        if (filter.matches(p) &&
            '${p.name} ${p.phone} ${p.code}'.toLowerCase().contains(query))
          p,
    ];
    list.sort(
      (a, b) => switch (sort) {
        BalanceSort.total => b.total.compareTo(a.total),
        BalanceSort.available => b.available.compareTo(a.available),
        BalanceSort.name => a.name.toLowerCase().compareTo(
          b.name.toLowerCase(),
        ),
      },
    );
    return list;
  }

  int get pageCount => (results.length / pageSize).ceil().clamp(1, 1 << 30);
  int get page => _page.clamp(0, pageCount - 1);
  void goTo(int value) {
    _page = value;
    _notify();
  }

  List<ClientBalance> get pageItems =>
      results.skip(page * pageSize).take(pageSize).toList();

  /// "1–10 de 34"
  String get range {
    final n = results.length;
    if (n == 0) return '0 resultados';
    final first = page * pageSize;
    return '${first + 1}–${first + pageItems.length} de $n';
  }
}
