// lib/web/admin/web_admin_dashboard.dart
//
// Panel web de administración. Usa los mismos controladores de la app
// (AdminDashboardController y ReferralsController); solo cambia la interfaz.
import 'package:base_app/admin_alerts/admin_alerts.dart';
import 'package:base_app/web/theme/web_theme.dart';
import 'package:base_app/admin_guests/guest_reserve_screen.dart';
import 'package:flutter/material.dart';
import 'package:base_app/modes/play_modes.dart';
import 'package:provider/provider.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/core/utils/download/browser_download.dart';
import 'package:base_app/data/api/admin_referrals_api.dart';
import 'package:base_app/data/api/api_service.dart';
import 'package:base_app/data/api/auth_api.dart';
import 'package:base_app/data/session/session_manager.dart';
import 'package:base_app/presentation/screens/admin_dashboard/logic/admin_dashboard_controller.dart';
import 'package:base_app/presentation/screens/admin_dashboard/logic/referrals_controller.dart';
import 'package:base_app/presentation/screens/admin_dashboard/widgets/games_report.dart';

import '../alerts/web_alerts.dart';
import '../shell/web_shell_layout.dart';
import '../theme/web_palette.dart';
import '../widgets/gold_button.dart';
import '../widgets/web_ui.dart';
import 'admin_games_page.dart';
import 'admin_players_page.dart';
import 'admin_referrals_page.dart';
import 'admin_users_page.dart';

enum _Section { overview, users, games, players, referrals, reserve }

class WebAdminDashboard extends StatefulWidget {
  const WebAdminDashboard({super.key});

  @override
  State<WebAdminDashboard> createState() => _WebAdminDashboardState();
}

class _WebAdminDashboardState extends State<WebAdminDashboard> {
  final _ctrl = AdminDashboardController();
  late final ReferralsController _refCtrl = ReferralsController(
    api: AdminReferralsApi(baseUrl: ApiService.defaultBaseUrl),
  );
  _Section _section = _Section.overview;
  // Datos del cliente cuando se llega a reservar desde su fila en Usuarios
  ({String name, String phone, String note}) _client = _noClient;
  static const _noClient = (name: '', phone: '', note: '');
  String _userName = '';
  bool _exporting = false;
  final _alerts = AdminAlertsController();
  // Lo que se abre al tocar un aviso (el número fuerza a reconstruir la página)
  AdminAlert? _focus;
  int _focusSeq = 0;

  @override
  void initState() {
    super.initState();
    _guardAndLoad();
  }

  @override
  void dispose() {
    _refCtrl.dispose();
    _alerts.dispose();
    super.dispose();
  }

  Future<void> _guardAndLoad() async {
    final session = SessionManager();
    if (await session.getRoleId() != 1) {
      // Sin rol admin: redirige en silencio al panel normal, sin revelar que
      // esta ruta es un panel de administración.
      if (mounted) {
        Navigator.of(
          context,
        ).pushNamedAndRemoveUntil('/dashboard', (_) => false);
      }
      return;
    }
    _alerts.start();
    await Future.wait([
      _ctrl.load(),
      _refCtrl.loadCommissions(status: 'requested'),
    ]);
    try {
      final token = await session.getToken();
      if (token != null && mounted) {
        final me = await context.read<AuthApi>().me(token);
        if (mounted) setState(() => _userName = (me['name'] ?? '').toString());
      }
    } catch (_) {}
  }

  Future<void> _report(ReportFormat format) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final games = await fetchReportGames();
      if (!mounted) return;
      if (games.isEmpty) {
        WebAlerts.toast(
          'Todavía no hay juegos con números reservados.',
          title: format.title,
          tone: AlertTone.info,
        );
        return;
      }
      final choice = await pickReport(context, format, games);
      if (choice == null) return;
      final file = await fetchReport(format, choice);
      downloadBytesInBrowser(
        file.bytes,
        fileName: file.name,
        mimeType: file.mimeType,
      );
      WebAlerts.toast(
        'Se descargó ${file.name}',
        title: 'Reporte listo',
        tone: AlertTone.success,
      );
    } catch (e) {
      await WebAlerts.dialog(
        title: 'No se pudo descargar',
        message: '$e',
        tone: AlertTone.error,
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _logout() async {
    final ok = await AppDialogs.confirmPlain(
      context: context,
      title: 'Cerrar sesión',
      message: '¿Seguro que quieres salir del panel?',
      okText: 'Salir',
      destructive: true,
      icon: Icons.logout_rounded,
    );
    if (!ok || !mounted) return;
    final nav = Navigator.of(context);
    await SessionManager().clear();
    nav.pushNamedAndRemoveUntil('/login', (_) => false);
  }

  /// Abre la misma pantalla de juego de los usuarios; al volver se refresca.
  Future<void> _openPlay() async {
    await Navigator.of(context).pushNamed('/dashboard');
    if (mounted) await _ctrl.load();
  }

  void _reserveFor(String name, String phone, String note) => setState(() {
    _client = (name: name, phone: phone, note: note);
    _section = _Section.reserve;
  });

  Future<void> _openAlerts() async {
    _alerts.load();
    final picked = await showDialog<AdminAlert>(
      context: context,
      // Este contexto está por fuera del tema del panel: sin esto las letras
      // salen oscuras sobre el fondo oscuro
      builder: (ctx) => Theme(
        data: buildWebTheme(),
        child: Dialog(
          alignment: Alignment.topRight,
          insetPadding: const EdgeInsets.all(16),
          backgroundColor: const Color(0xFF14141C),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 620),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 8, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Pendientes por atender',
                          style: WebPalette.display(
                            18,
                            weight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Cerrar',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: AdminAlertsView(
                    ctrl: _alerts,
                    onOpen: (a) => Navigator.pop(ctx, a),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _focus = picked;
      _focusSeq++;
      _client = _noClient;
      _section = picked.kind == AlertKind.gold
          ? _Section.players
          : _Section.referrals;
    });
  }

  void _go(_Section s) {
    setState(() {
      _section = s;
      _client = _noClient;
      _focus = null;
    });
    _alerts.load();
    if (s == _Section.overview) {
      _ctrl.load();
      _refCtrl.loadCommissions(status: 'requested');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_ctrl, _refCtrl]),
      builder: (context, _) {
        final pending = _refCtrl.pendingCommissionsCount;
        final (title, subtitle) = switch (_section) {
          _Section.overview => ('Resumen', 'Estado general de la plataforma'),
          _Section.users => ('Usuarios', 'Cuentas, roles y planes'),
          _Section.games => ('Juegos', 'Programación de sorteos y resultados'),
          _Section.players => ('Jugadores', 'Números reservados por juego'),
          _Section.referrals => (
            'Referidos y pagos',
            'Comisiones, retiros y comprobantes',
          ),
          _Section.reserve => (
            'Reservar a cliente',
            'Para alguien que juega sin tener cuenta',
          ),
        };

        final body = switch (_section) {
          _Section.overview => _Overview(
            ctrl: _ctrl,
            refCtrl: _refCtrl,
            onGo: _go,
            onExport: () => _report(ReportFormat.excel),
            onPdfReport: () => _report(ReportFormat.pdf),
          ),
          _Section.users => AdminUsersPage(ctrl: _ctrl, onReserve: _reserveFor),
          _Section.games => AdminGamesPage(ctrl: _ctrl),
          _Section.players => AdminPlayersPage(
            key: ValueKey('players$_focusSeq'),
            ctrl: _ctrl,
            goldGame: _focus?.gameId,
          ),
          _Section.referrals => AdminReferralsPage(
            key: ValueKey('referrals$_focusSeq'),
            ctrl: _refCtrl,
            startInPlans: _focus?.kind == AlertKind.plan,
          ),
          _Section.reserve => GuestReserveScreen(
            key: ValueKey(_client),
            embedded: true,
            name: _client.name,
            phone: _client.phone,
            note: _client.note,
          ),
        };

        return WebShellLayout(
          items: [
            const WebNavItem(Icons.space_dashboard_outlined, 'Resumen'),
            const WebNavItem(Icons.people_alt_outlined, 'Usuarios'),
            const WebNavItem(Icons.casino_outlined, 'Juegos'),
            const WebNavItem(Icons.sports_esports_outlined, 'Jugadores'),
            WebNavItem(
              Icons.payments_outlined,
              'Referidos y pagos',
              badge: pending,
            ),
            const WebNavItem(
              Icons.person_add_alt_1_outlined,
              'Reservar a cliente',
            ),
            const WebNavItem(Icons.confirmation_number_outlined, 'Jugar'),
          ],
          selected: _section.index,
          // "Jugar" va al final y no es una sección
          onSelect: (i) => i < _Section.values.length
              ? _go(_Section.values[i])
              : _openPlay(),
          title: title,
          subtitle: subtitle,
          userName: _userName,
          userRole: 'Administrador',
          onLogout: _logout,
          actions: [
            ListenableBuilder(
              listenable: _alerts,
              builder: (context, _) {
                final n = _alerts.total;
                return Badge(
                  isLabelVisible: n > 0,
                  backgroundColor: const Color(0xFFC62828),
                  textColor: Colors.white,
                  label: Text(n > 99 ? '99+' : '$n'),
                  child: WebIconButton(
                    icon: n > 0
                        ? Icons.notifications_active_rounded
                        : Icons.notifications_none_rounded,
                    tooltip: n == 0
                        ? 'Avisos: nada pendiente'
                        : 'Avisos: $n pendientes',
                    onPressed: _openAlerts,
                  ),
                );
              },
            ),
            WebIconButton(
              icon: Icons.picture_as_pdf_outlined,
              tooltip: 'Reporte de juegos (PDF)',
              onPressed: _exporting ? null : () => _report(ReportFormat.pdf),
            ),
            WebIconButton(
              icon: _exporting
                  ? Icons.hourglass_top_rounded
                  : Icons.file_download_outlined,
              tooltip: 'Reporte de juegos (Excel)',
              onPressed: _exporting ? null : () => _report(ReportFormat.excel),
            ),
          ],
          body: body,
        );
      },
    );
  }
}

class _Overview extends StatelessWidget {
  final AdminDashboardController ctrl;
  final ReferralsController refCtrl;
  final ValueChanged<_Section> onGo;
  final VoidCallback onExport;
  final VoidCallback onPdfReport;

  const _Overview({
    required this.ctrl,
    required this.refCtrl,
    required this.onGo,
    required this.onExport,
    required this.onPdfReport,
  });

  String _k(List<String> keys) {
    final k = ctrl.kpis ?? const {};
    for (final key in keys) {
      if (k[key] != null) return '${k[key]}';
    }
    return '0';
  }

  @override
  Widget build(BuildContext context) {
    if (ctrl.loading && ctrl.kpis == null) {
      return const WebPage(children: [TableSkeleton(rows: 5)]);
    }
    if (ctrl.error != null && ctrl.kpis == null) {
      return WebPage(
        children: [
          WebPanel(
            child: EmptyState(
              icon: Icons.error_outline_rounded,
              title: 'No se pudo cargar el resumen',
              message: ctrl.error,
              action: GoldButton(
                label: 'Reintentar',
                expand: false,
                onPressed: ctrl.load,
              ),
            ),
          ),
        ],
      );
    }

    final requests = refCtrl.commissions.take(5).toList();

    return WebPage(
      children: [
        _Welcome(onExport: onExport, onGames: () => onGo(_Section.games)),
        const SizedBox(height: 22),
        const PlayModesCard(),
        const SizedBox(height: 22),
        ResponsiveGrid(
          minItemWidth: 220,
          children: [
            StatTile(
              label: 'Usuarios',
              value: _k(['users', 'total_users', 'usuarios']),
              icon: Icons.people_alt_outlined,
              onTap: () => onGo(_Section.users),
            ),
            StatTile(
              label: 'Juegos',
              value: _k(['games', 'total_games', 'juegos']),
              icon: Icons.casino_outlined,
              color: WebPalette.violet,
              onTap: () => onGo(_Section.games),
            ),
            StatTile(
              label: 'Jugadores',
              value: _k(['players', 'total_players', 'jugadores']),
              icon: Icons.sports_esports_outlined,
              color: WebPalette.emerald,
              onTap: () => onGo(_Section.players),
            ),
            StatTile(
              label: 'Retiros pendientes',
              value: '${refCtrl.pendingCommissionsCount}',
              icon: Icons.pending_actions_outlined,
              color: WebPalette.amber,
              onTap: () => onGo(_Section.referrals),
            ),
          ],
        ),
        const SizedBox(height: 22),
        LayoutBuilder(
          builder: (context, c) {
            final quick = WebPanel(
              title: 'Acciones rápidas',
              icon: Icons.bolt_rounded,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _QuickAction(
                    Icons.event_available_rounded,
                    'Programar un sorteo',
                    'Lotería, fecha y hora',
                    () => onGo(_Section.games),
                  ),
                  _QuickAction(
                    Icons.emoji_events_outlined,
                    'Publicar ganador',
                    'Notifica a los jugadores',
                    () => onGo(_Section.games),
                  ),
                  _QuickAction(
                    Icons.workspace_premium_outlined,
                    'Activar plan a un usuario',
                    'Pago por fuera de Play',
                    () => onGo(_Section.users),
                  ),
                  _QuickAction(
                    Icons.picture_as_pdf_outlined,
                    'Reporte de juegos (PDF)',
                    'Activos o cerrados, uno o todos',
                    onPdfReport,
                  ),
                  _QuickAction(
                    Icons.file_download_outlined,
                    'Reporte de juegos (Excel)',
                    'Activos o cerrados, uno o todos',
                    onExport,
                  ),
                ],
              ),
            );
            final pendingPanel = WebPanel(
              title: 'Retiros por pagar',
              subtitle: 'Últimas solicitudes de los usuarios',
              icon: Icons.request_page_outlined,
              actions: [
                TextButton(
                  onPressed: () => onGo(_Section.referrals),
                  child: const Text('Ver todas'),
                ),
              ],
              child: requests.isEmpty
                  ? const EmptyState(
                      icon: Icons.task_alt_rounded,
                      title: 'Todo al día',
                      message: 'No hay retiros pendientes.',
                    )
                  : Column(
                      children: [
                        for (final r in requests)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: WebPalette.amber.withValues(
                                      alpha: 0.14,
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.account_balance_wallet_outlined,
                                    size: 18,
                                    color: WebPalette.amber,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: CellText(r.userName, strong: true),
                                ),
                                Text(
                                  fmtCop(r.amountCop),
                                  style: WebPalette.display(
                                    14,
                                    weight: FontWeight.w700,
                                    color: WebPalette.goldLight,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
            );
            if (c.maxWidth < 900) {
              return Column(
                children: [quick, const SizedBox(height: 18), pendingPanel],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: quick),
                const SizedBox(width: 18),
                Expanded(child: pendingPanel),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _Welcome extends StatelessWidget {
  final VoidCallback onExport;
  final VoidCallback onGames;
  const _Welcome({required this.onExport, required this.onGames});

  @override
  Widget build(BuildContext context) {
    final h = DateTime.now().hour;
    final greet = h < 12
        ? 'Buenos días'
        : (h < 19 ? 'Buenas tardes' : 'Buenas noches');
    return WebPanel(
      highlight: true,
      child: Wrap(
        spacing: 20,
        runSpacing: 16,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '$greet 👋',
                style: WebPalette.display(26, weight: FontWeight.w800),
              ),
              const SizedBox(height: 6),
              Text(
                'Esto es lo que está pasando hoy en CM APP.',
                style: WebPalette.body(14.5),
              ),
            ],
          ),
          Wrap(
            spacing: 12,
            runSpacing: 10,
            children: [
              GhostButton(
                label: 'Exportar',
                icon: Icons.file_download_outlined,
                onPressed: onExport,
              ),
              GoldButton(
                label: 'Gestionar juegos',
                icon: Icons.arrow_forward_rounded,
                expand: false,
                onPressed: onGames,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _QuickAction extends StatefulWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  const _QuickAction(this.icon, this.title, this.subtitle, this.onTap);

  @override
  State<_QuickAction> createState() => _QuickActionState();
}

class _QuickActionState extends State<_QuickAction> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: Colors.white.withValues(alpha: _hover ? 0.07 : 0.03),
            border: Border.all(
              color: _hover
                  ? WebPalette.gold.withValues(alpha: 0.4)
                  : WebPalette.glassBorder,
            ),
          ),
          child: Row(
            children: [
              Icon(widget.icon, color: WebPalette.goldLight, size: 22),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      style: WebPalette.body(
                        14.5,
                        weight: FontWeight.w700,
                        color: WebPalette.text,
                      ),
                    ),
                    Text(widget.subtitle, style: WebPalette.body(12.5)),
                  ],
                ),
              ),
              AnimatedSlide(
                offset: Offset(_hover ? 0.2 : 0, 0),
                duration: const Duration(milliseconds: 160),
                child: const Icon(
                  Icons.chevron_right_rounded,
                  color: WebPalette.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
