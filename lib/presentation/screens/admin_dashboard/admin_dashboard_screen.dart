// lib/presentation/screens/admin_dashboard/admin_dashboard_screen.dart

import 'package:base_app/admin_guests/guest_actions.dart';
import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/admin_alerts/admin_alerts.dart';
import 'package:base_app/balance/balance_cards.dart';
import 'package:base_app/gold/gold_admin_view.dart';
import 'package:flutter/material.dart';
import 'package:base_app/modes/play_modes.dart';
import 'logic/admin_dashboard_controller.dart';
import 'widgets/admin_play_button.dart';
import 'widgets/kpi_grid.dart';
import 'widgets/loans_by_month_chart.dart';
import 'package:base_app/data/session/session_manager.dart';
import '../dashboard/widgets/help_bottom_sheet.dart';
import 'widgets/users_bottom_sheet.dart';
import 'widgets/games_bottom_sheet.dart';
import 'widgets/players_bottom_sheet.dart';
import 'widgets/referrals_bottom_sheet.dart';
import 'widgets/games_report.dart';
import 'widgets/report_delivery.dart';
import 'package:base_app/presentation/screens/admin_dashboard/logic/referrals_controller.dart';
import 'package:base_app/data/api/admin_referrals_api.dart';
import 'package:base_app/data/api/api_service.dart';



class AdminDashboardScreen extends StatefulWidget {
  const AdminDashboardScreen({super.key});
  @override
  State<AdminDashboardScreen> createState() => _AdminDashboardScreenState();
}

class _AdminDashboardScreenState extends State<AdminDashboardScreen> {
  late final AdminDashboardController ctrl;
  late final ReferralsController _refCtrl;
  final _alerts = AdminAlertsController();

  @override
  void initState() {
    super.initState();
    ctrl = AdminDashboardController();

    _refCtrl = ReferralsController(
      api: AdminReferralsApi(baseUrl: ApiService.defaultBaseUrl),
    );
    _refCtrl.addListener(() {
      if (mounted) setState(() {});
    });

    _guardAndLoad();

    // 👇 carga las comisiones pendientes (para KPI de Referidos)
    _refCtrl.loadCommissions(status: 'requested');
  }

  Future<void> _guardAndLoad() async {
    final roleId = await SessionManager().getRoleId();
    if (roleId != 1) {
      // Sin rol admin: se vuelve en silencio, sin revelar que esto es un panel
      // de administración (no se muestra ningún mensaje).
      if (mounted) Navigator.of(context).maybePop();
      return;
    }
    _alerts.start();
    await ctrl.load();
    if (mounted) setState(() {});
  }

  void _openFaq() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      barrierColor: Colors.transparent,
      backgroundColor: Colors.transparent,
      builder: (_) => const HelpBottomSheet(),
    );
  }

  Future<void> _confirmAndLogout() async {
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: 'Cerrar sesión',
      message: '¿Seguro que quieres salir de tu cuenta?',
      okText: 'Salir',
      destructive: true,
      icon: Icons.logout_rounded,
    );
    if (ok == true) {
      await SessionManager().clear();
      if (!mounted) return;
      Navigator.of(context).pushNamedAndRemoveUntil('/login', (_) => false);
    }
  }

  bool _buildingReport = false;

  /// Descarga un reporte (Excel o PDF) y ofrece abrirlo o compartirlo.
  Future<void> _downloadReport(ReportFormat format) async {
    if (_buildingReport) return;
    _buildingReport = true;
    final messenger = ScaffoldMessenger.of(context);
    void notify(String text) =>
        messenger.showAppSnackBar(SnackBar(content: Text(text)));
    try {
      final games = await fetchReportGames();
      if (!mounted) return;
      if (games.isEmpty) {
        notify('Todavía no hay juegos con números reservados.');
        return;
      }
      final choice = await pickReport(context, format, games);
      if (choice == null) return;
      notify('Generando el reporte…');
      final report = await fetchReport(format, choice);

      if (!mounted) return;
      await deliverReport(context, report);
    } catch (e) {
      debugPrint('Error en el reporte: $e');
      notify('No se pudo descargar el reporte.');
    } finally {
      _buildingReport = false;
    }
  }

  void _openUsersSheet() async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => UsersBottomSheet(
        loader: () async {
          final list = await ctrl.loadAllUsers();
          debugPrint(
            '[users loader] first map: ${list.isNotEmpty ? list.first : 'empty'}',
          );
          return list.map<UserRow>((m) => UserRow.fromJson(m)).toList();
        },
        onUpdateRole: (userId, newRoleId) async {
          final m = await ctrl.updateUserRole(userId, newRoleId);
          try {
            return UserRow.fromJson(Map<String, dynamic>.from(m));
          } catch (_) {
            return null;
          }
        },
        onDelete: (userId) => ctrl.deleteUser(userId),
        onLoadDetail: (userId) => ctrl.loadUserDetail(userId),
        // ⭐ NUEVO: activar PRO manualmente (30 días)
        onManualGrantPro: (userId, productId) async {
          final resp = await ctrl.manualGrantPro(
            userId: userId,
            productId: productId, // viene desde UsersBottomSheet
            days: 30,
          );
          return resp;
        },
      ),
    );

    // al cerrar el sheet, refresca KPIs
    await ctrl.load();
    if (mounted) setState(() {});
  }

  void _openGamesSheet() async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => GamesBottomSheet(
        loader: ({String q = ''}) async {
          final list = await ctrl.loadAllGames(q: q);
          int toInt(dynamic v) {
            if (v == null) return 0;
            if (v is num) return v.toInt();
            if (v is String) return int.tryParse(v) ?? 0;
            return 0;
          }

          String toStr(dynamic v) => v?.toString() ?? '';
          return list
              .map(
                (m) => GameRow(
                  id: toInt(m['id']),
                  lotteryName: toStr(m['lottery_name']),
                  playedDate: toStr(m['played_date']),
                  playedTime: toStr(m['played_time']),
                  playersCount: toInt(m['players_count']),
                  winningNumber: m['winning_number'] == null
                      ? null
                      : toInt(m['winning_number']),
                  stateId:
                      m['state_id'] == null ? null : toInt(m['state_id']),
                  digits: toInt(m['digits'] ?? 3),
                  goldResult: m['gold_result'] as String?,
                ),
              )
              .toList();
        },
        loadLotteries: ctrl.loadLotteries,
        countLoader: ({String q = ''}) => ctrl.countAllGames(q: q),
        onDelete: (gameId) => ctrl.deleteGame(gameId),
        onSetWinner: (id, n) => ctrl.setGameWinner(id, n),
        onUpdate: (id, input) => ctrl.updateGame(id, input),
      ),
    );

    await ctrl.load();
    if (mounted) setState(() {});
  }

  void _openPlayersSheet() async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => PlayersBottomSheet(
        loader: ({String q = '', String state = 'active'}) async {
          final list = await ctrl.loadAllPlayers(q: q, state: state);
          return list.map<PlayerRow>((m) {
            final int playerDigits = (m['digits'] as num?)?.toInt() ?? 3;

            String toDigits(dynamic e) {
              final s = e.toString();
              final neg = s.startsWith('-');
              final core = neg ? s.substring(1) : s;
              final padded = core.padLeft(playerDigits, '0');
              return neg ? '-$padded' : padded;
            }

            final nums =
                (m['numbers'] as List? ?? const []).map(toDigits).toList();

            return PlayerRow(
              id: (m['user_id'] as num).toInt(),
              name: (m['player_name'] ?? '').toString(),
              code: (m['code'] ?? m['public_code'] ?? '').toString(),
              gameId: (m['game_id'] as num).toInt(),
              lotteryName: (m['lottery_name'] ?? '').toString(),
              playedDate: (m['played_date'] ?? '').toString(),
              playedTime: (m['played_time'] ?? '').toString(),
              numbers: nums,
              digits: playerDigits,
              goldStatus: m['gold_status'] as String?,
            );
          }).toList();
        },
        countLoader: ({String q = '', String state = 'active'}) =>
            ctrl.countAllPlayers(q: q, state: state),
        onUpdateNumbers: (userId, gameId, numbers) =>
            ctrl.updatePlayerNumbers(
                userId: userId, gameId: gameId, numbers: numbers),
        onDelete: (userId, gameId) =>
            ctrl.deletePlayerNumbers(userId: userId, gameId: gameId),
        onOpen: null,
      ),
    );

    await ctrl.load();
    if (mounted) setState(() {});
  }

  Future<void> _openAlerts() async {
    _alerts.load();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (alertsContext) => Scaffold(
          appBar: AppBar(title: const Text('Pendientes por atender')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: AdminAlertsView(
                  ctrl: _alerts,
                  onOpen: (a) => _openAlert(alertsContext, a),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await ctrl.load();
    await _refCtrl.loadCommissions(status: 'requested');
    if (mounted) setState(() {});
  }

  /// Lleva al sitio donde se resuelve; al volver, la lista se actualiza.
  Future<void> _openAlert(BuildContext from, AdminAlert a) async {
    switch (a.kind) {
      case AlertKind.withdrawal:
        await _showReferralsSheet(from, initialTab: 1);
      case AlertKind.plan:
        await Navigator.of(from).push(
          MaterialPageRoute(
            builder: (_) => Scaffold(
              appBar: AppBar(title: const Text('Suscripciones con saldo')),
              body: const SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: BalanceRequestsCard(),
              ),
            ),
          ),
        );
      case AlertKind.gold:
        await Navigator.of(from).push(
          MaterialPageRoute(
            builder: (_) => Scaffold(
              appBar: AppBar(title: const Text('Reservas Gold')),
              body: SafeArea(
                child: GoldAdminView(
                  section: GoldSection.players,
                  initialGameId: a.gameId,
                ),
              ),
            ),
          ),
        );
    }
    await _alerts.load();
  }

  Future<void> _showReferralsSheet(BuildContext from, {int initialTab = 0}) =>
      showModalBottomSheet(
        context: from,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (_) => DefaultTabController(
          length: 3, // Resumen / Comisiones / Pagos
          initialIndex: initialTab,
          child: const ReferralsBottomSheet(
            onPaySelected: null,
            onOpenUser: null,
            onToggleSelectCommission: null,
            onMarkAsPaid: null,
          ),
        ),
      );

  void _openReferralsSheet() async {
    await _showReferralsSheet(context);
    await _alerts.load();
    await ctrl.load();
    await _refCtrl.loadCommissions(status: 'requested');
    if (mounted) setState(() {});
  }

  /// Abre la misma pantalla de juego de los usuarios; al volver se refresca.
  Future<void> _openPlay() async {
    await Navigator.of(context).pushNamed('/dashboard');
    await ctrl.load();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    debugPrint('[screen] build() kpis=${ctrl.kpis}');
    final theme = Theme.of(context);

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        elevation: 0,
        title: ShaderMask(
          shaderCallback: (bounds) => const LinearGradient(
            colors: [Color(0xFFD4AF37), Color(0xFFF5C842), Color(0xFFD4AF37)],
          ).createShader(bounds),
          child: Text(
            'Admin',
            style: theme.textTheme.titleLarge?.copyWith(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
            ),
          ),
        ),
        centerTitle: true,
        iconTheme: const IconThemeData(color: Color(0xFFD4AF37)),
        actionsIconTheme: const IconThemeData(color: Color(0xFFD4AF37)),
        leading: IconButton(
          tooltip: 'Preguntas frecuentes',
          icon: const Icon(Icons.help_outline),
          onPressed: _openFaq,
        ),
        actions: [
          AdminBell(ctrl: _alerts, onPressed: _openAlerts),
          IconButton(
            tooltip: 'Reporte de juegos (PDF)',
            icon: const Icon(Icons.picture_as_pdf_outlined),
            onPressed: () => _downloadReport(ReportFormat.pdf),
          ),
          IconButton(
            tooltip: 'Reporte de juegos (Excel)',
            icon: const Icon(Icons.grid_on_outlined),
            onPressed: () => _downloadReport(ReportFormat.excel),
          ),
          IconButton(
            tooltip: 'Cerrar sesión',
            icon: const Icon(Icons.logout),
            onPressed: _confirmAndLogout,
          ),
        ],

      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Color(0xFFF5F5F5)],
              ),
            ),
          ),
          SafeArea(
            child: AnimatedBuilder(
              animation: ctrl,
              builder: (_, __) {
                if (ctrl.loading) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (ctrl.error != null) {
                  return Center(child: Text('Error: ${ctrl.error}'));
                }
                if (ctrl.kpis == null) {
                  return const Center(child: Text('Sin datos'));
                }

                final mergedKpis = {
                  ...?ctrl.kpis,
                  'referrals': _refCtrl.pendingCommissionsCount,
                };

                return RefreshIndicator(
                  onRefresh: () async {
                    await Future.wait([
                      ctrl.load(),
                      _refCtrl.loadCommissions(status: 'requested'),
                    ]);
                  },
                  child: SingleChildScrollView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'Resumen general',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: const Color(0xFF4A3800),
                          ),
                        ),
                        const SizedBox(height: 8),
                        KpiGrid(
                          kpis: mergedKpis,
                          onUsersTap: _openUsersSheet,
                          onGamesTap: _openGamesSheet,
                          onPlayersTap: _openPlayersSheet,
                          onReferralsTap: _openReferralsSheet,
                        ),
                        const SizedBox(height: 16),
                        const PlayModesCard(),
                        const SizedBox(height: 16),
                        AdminPlayButton(onPressed: _openPlay),
                        const SizedBox(height: 10),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.person_add_alt_1_outlined),
                          label: const Text('Reservar a un cliente sin cuenta'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(52),
                          ),
                          onPressed: () async {
                            await openGuestReserve(context);
                            await ctrl.load();
                            if (mounted) setState(() {});
                          },
                        ),
                        const SizedBox(height: 24),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _alerts.dispose();
    _refCtrl.dispose();
    super.dispose();
  }
}
