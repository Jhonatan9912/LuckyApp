import 'package:base_app/gold/gold_play_view.dart';
import 'package:flutter/material.dart';
import 'package:base_app/modes/play_modes.dart';
import 'widgets/ball_tube.dart';
import 'widgets/play_button.dart';
import 'widgets/action_buttons.dart';
import 'controller/dashboard_controller.dart';
import 'widgets/help_bottom_sheet.dart';
import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/data/api/games_api.dart';
import 'package:base_app/data/api/auth_api.dart';
import 'package:base_app/data/session/session_manager.dart';
import 'package:base_app/domain/auth/auth_repository.dart';
import 'widgets/empty_selection_placeholder.dart';
import 'package:base_app/core/config/env.dart';
import 'package:base_app/core/utils/formatters.dart';
import 'widgets/dashboard_app_bar.dart';
import 'widgets/selection_row.dart';
import 'widgets/big_ball_overlay.dart';
import 'dart:async';
import 'widgets/selection_tabs.dart' as tabs;
import 'widgets/history_panel.dart' as hist;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:provider/provider.dart'; // (si aún no lo tienes)
import 'package:base_app/presentation/providers/subscription_provider.dart';
import 'package:base_app/presentation/widgets/premium_gate.dart';
import 'package:base_app/presentation/widgets/subscription/subscription_sheet.dart';
import 'package:base_app/presentation/providers/referral_provider.dart';
import 'package:base_app/presentation/widgets/referrals/referral_payout_tile.dart';
import 'package:base_app/presentation/screens/referrals/referrals_tab.dart';
import 'package:base_app/presentation/widgets/payout_request_sheet.dart';
import 'package:base_app/presentation/widgets/notifications/notifications_bottom_sheet.dart';
import 'package:base_app/core/utils/url_utils.dart';
import 'package:base_app/core/config/links.dart';
import 'widgets/social_dock.dart';
import 'widgets/social_dock_with_label.dart';
import 'package:base_app/core/utils/lottery_number_format.dart';
import 'package:base_app/presentation/screens/dashboard/logic/game_mode.dart';

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen>
    with WidgetsBindingObserver {
  bool _hydrating = true; // ← mientras hidrato estado inicial, oculto JUGAR/placeholder
  bool _dialogBusy = false; // evita abrir 2 diálogos a la vez
  bool _scheduleShownOnce = false; // no repetir alerta de programado

  VoidCallback? _subsListener;

  Future<void> _safeShow(Future<void> Function() task) async {
    if (!mounted || _dialogBusy) return;
    _dialogBusy = true;
    try {
      await task();
    } finally {
      _dialogBusy = false;
    }
  }

  late final DashboardController _ctrl;

  Timer? _notifTimer; // 👈 timer para notificaciones
  int _tabIndex = 0; // 0 = Juego, 1 = Historial
  // Espaciados (ajústalos a tu gusto)


double gapTop = 0;        // 0 o 4
double gapTubeTabs = 0;   // ya no lo usas, puedes dejarlo en 0 o borrarlo
double gapGameTop = 8;    // 8 o 10
double gapHistoryTop = 8;

  // === espacio inferior dinámico para que nada quede debajo del FAB/JUGAR ===
  double get _contentBottomSafe {
    
    const double buttonsHeight = 72; // alto aprox del botón + sombra
    final bottomInset = MediaQuery.of(context).padding.bottom;
    return bottomInset + buttonsHeight + 16; // margen extra
  }
int get uiDigits => _ctrl.digitsPerBall;

Future<void> _showReserveSuccessDialog({required bool completed}) async {
  if (!mounted) return;

  final rawNumbers = _ctrl.numbers;

  // ---------- Cálculo ROBUSTO de dígitos ----------
  int digits = uiDigits; // fuente de verdad (controller)

  if (digits <= 0) digits = 3;

  // Si algún número tiene más cifras, nos ajustamos a eso
  int inferred = digits;
  for (final n in rawNumbers) {
    final len = n.toString().length;
    if (len > inferred) inferred = len;
  }

  // Normalizamos un poco (mínimo 3, máximo 6 por seguridad)
  if (inferred < 3) inferred = 3;
  if (inferred > 6) inferred = 6;
  digits = inferred;

final formatted = rawNumbers
    .map((n) => formatGameNumber(n, uiDigits))
    .join(' - ');

  final title = '¡Reserva confirmada!';
  final message = completed
      ? 'Tus números se han reservado:\n$formatted\n\nEl juego se completó y se abrió uno nuevo automáticamente.'
      : 'Tus números se han reservado:\n$formatted';

  await _showSuccess(message, title: title);

  if (completed && mounted) {
    _ctrl.resetToInitial();
    setState(() {});
  }
}

void _onDigitsChanged(int value) async {
  if (uiDigits == value) return;

  // Para 4+ dígitos, verificar el plan antes de cambiar el modo
  // Para 2 y 3 siempre se puede seleccionar (se bloquea en reserve si no tiene plan)
  if (value >= 4) {
    final subs = context.read<SubscriptionProvider>();
    final int maxDigits = subs.maxDigits ?? 0;
    if (value > maxDigits) {
      await _openSubscriptionSheet();
      return;
    }
  }

  _ctrl.setDigitsPerBall(value);

  setState(() => _hydrating = true);
  await _ctrl.loadHistory();
  await _ctrl.restoreSelectionIfAny();
  if (mounted) setState(() => _hydrating = false);
}

  void _showHelp() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => const HelpBottomSheet(),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final session = SessionManager();
    final gamesApi = GamesApi(baseUrl: Env.apiBaseUrl);
    final authApi = AuthApi(baseUrl: Env.apiBaseUrl);
    final authRepo = AuthRepository(api: authApi, session: session);

    _ctrl = DashboardController(
      gamesApi: gamesApi,
      authRepo: authRepo,
      session: session,
      devUserId: 8,
    );

    // Sincroniza PRO con el provider (lo de siempre)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final subs = context.read<SubscriptionProvider>();

_subsListener = () {
  _ctrl.applyPremiumFromStore(
    premium: subs.isPremium,
    planDigits: subs.maxDigits ?? 3,  // 3 como mínimo de UI (libre preview hasta 3 cifras)
  );
};
subs.addListener(_subsListener!);

_ctrl.applyPremiumFromStore(
  premium: subs.isPremium,
  planDigits: subs.maxDigits ?? 3,
);

    });

    // 🔹 HIDRATACIÓN INICIAL
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _ctrl.initSession();
      if (!mounted) return;

      if (!_ctrl.sessionReady) {
        // Sin sesión: igual dejamos mostrar el botón JUGAR
        if (mounted) setState(() => _hydrating = false);
        return;
      }

      setState(() => _hydrating = true);
      await _ctrl.loadHistory();
      _ctrl.resetToInitial();
      if (mounted) setState(() => _hydrating = false);

      // ====== resto de tu código tal cual ======
      final subs = context.read<SubscriptionProvider>();
      final refs = context.read<ReferralProvider>();
      unawaited(subs.configureBilling());
      unawaited(subs.refresh(force: true));
      unawaited(refs.load(refresh: true));
      unawaited(_ctrl.loadReferralCode());

      await _safeShow(() async {
        await _checkScheduleNotice();
      });

      await _ctrl.loadNotifications();
      await _safeShow(() async {
        await _checkNotifications();
      });

      _notifTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
        if (_dialogBusy) return;

        await _ctrl.loadNotifications();
        await _safeShow(() async {
          await _checkNotifications();
        });

        if (!_scheduleShownOnce) {
          await _safeShow(() async {
            await _checkScheduleNotice();
          });
        }
      });
    });
  }

  @override
  void dispose() {
    _notifTimer?.cancel(); // 👈 cancela el timer al cerrar la pantalla
    _ctrl.dispose();

    // 🔻 Quita el listener para evitar leaks
    try {
      final subs = context.read<SubscriptionProvider>();
      if (_subsListener != null) subs.removeListener(_subsListener!);
    } catch (_) {
      // Si el provider ya no está en el árbol, ignoramos
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
Widget build(BuildContext context) {
return AnimatedBuilder(
  animation: _ctrl,
  builder: (context, __) {
      final subs = context.watch<SubscriptionProvider>();
      final isPro = subs.isPremium;

      // Cifras máximas del plan (null = sin plan, 2 = starter, 3 = lite, etc.)
      final int maxDigits = subs.maxDigits ?? 0;

      return Scaffold(
        appBar: DashboardAppBar(
          onHelp: _showHelp,
          isLoggedIn: _ctrl.authToken?.isNotEmpty == true,
          onLogout: () async {
            if (!mounted) return;
            if (_dialogBusy) return;
            _dialogBusy = true;

            final navigator = Navigator.of(context, rootNavigator: true);
            final messenger = ScaffoldMessenger.maybeOf(context);
            final subs = context.read<SubscriptionProvider>();

            try {
              _notifTimer?.cancel();
              _notifTimer = null;

              showDialog(
                context: navigator.context,
                barrierDismissible: false,
                builder: (_) => const Center(child: CircularProgressIndicator()),
              );

              subs.clear();
              await _ctrl.logout();

              while (navigator.canPop()) {
                navigator.pop();
              }
              navigator.pushNamedAndRemoveUntil('/login', (_) => false);
            } catch (e) {
              if (navigator.canPop()) navigator.pop();
              messenger?.showAppSnackBar(
                SnackBar(content: Text('No se pudo cerrar sesión: $e')),
              );
            } finally {
              _dialogBusy = false;
            }
          },
          ctrl: _ctrl,
          onBellTap: _openNotifications,
        ),

        floatingActionButton: isPro || _gold
            ? null
            : FloatingActionButton.extended(
                onPressed: () => Navigator.pushNamed(context, '/pro'),
                icon: const Icon(Icons.workspace_premium),
                label: const Text('Pro'),
              ),

        body: SafeArea(
          top: false,
          bottom: true,
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [Colors.white, Color(0xFFF5F5F5)],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
            child: Stack(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: gapTop),

                    Consumer2<SubscriptionProvider, ReferralProvider>(
                      builder: (_, subs, refs, __) {
                        return ReferralPayoutTile(
                          code: _ctrl.referralCode,
                          minToWithdraw: 100000,
                          onWithdraw: () async {
                            final submitted = await showPayoutRequestSheet(context);
                            if (submitted == true && context.mounted) {
                              ScaffoldMessenger.of(context).showAppSnackBar(
                                const SnackBar(content: Text('Solicitud de retiro enviada')),
                              );
                            }
                          },
                        );
                      },
                    ),

if (isPro) ...[
  Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
    child: subs.isTrial
        ? _TrialBadge(onTap: _openSubscriptionSheet)
        : _ProBadge(onTap: _openSubscriptionSheet),
  ),
  const SizedBox(height: 10),
],


if (_gold)
  Expanded(child: _goldBody(uiDigits, maxDigits)),

// ❌ QUITA este wrapper:
// Transform.translate(offset: const Offset(0, -20), child: Column(...))

if (!_gold) Column(
  children: [
    if (_tabIndex == 0)
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
        child: Center(
          child: _GameModeSelector(
            digits: uiDigits,
            maxDigits: maxDigits,
            disabled: _ctrl.animating || _ctrl.reserving,
            onChanged: _onModeSelected,
          ),
        ),
      ),

    // ❌ QUITA ESTO para no meter más espacio:
    // const SizedBox(height: 4),

    // ✅ Si aún ves espacio, ajusta -8 / -10 / -12
Transform.translate(
  offset: const Offset(0, -10),
  child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      BallTube(
        numbers: _ctrl.numbers,
        animating: _ctrl.animating,
        digits: uiDigits,
      ),
    ],
  ),
),


    // ✅ Tabs pueden seguir subiendo, eso está bien
    Transform.translate(
      offset: const Offset(0, -60),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: tabs.SelectionTabs(
          index: _tabIndex,
          historyUnlocked: isPro && (subs.maxDigits ?? 0) >= uiDigits,
          onHistoryLocked: _openSubscriptionSheet,
          onChanged: (i) async {
            setState(() => _tabIndex = i);
            if (i == 1) {
              await _ctrl.loadHistory();
            } else if (i == 0) {
              await _ctrl.loadHistory();
              setState(() {});
            } else if (i == 2) {
              await context.read<ReferralProvider>().load();
            }
          },
        ),
      ),
    ),
  ],
),


                    if (_gold)
                      const SizedBox.shrink()
                    else if (_tabIndex == 0) ...[
                      SizedBox(height: gapGameTop),
                      Expanded(
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            return SingleChildScrollView(
                              padding: EdgeInsets.fromLTRB(16, 0, 16, _contentBottomSafe),
                              child: PremiumGate(
                                bypass: isPro && (subs.maxDigits ?? 0) >= uiDigits,
                                onGoPro: () => Navigator.pushNamed(context, '/pro'),
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: _hydrating
                                      ? const SizedBox.shrink()
                                      : (_ctrl.hasAdded && !_isCurrentGameClosed())
                                          ? Padding(
                                              padding: const EdgeInsets.only(top: 6),
                                              child: SelectionRow(
                                                balls: _ctrl.displayedBalls,
                                                digits: uiDigits,
                                              ),
                                            )
                                          : EmptySelectionPlaceholder(digits: uiDigits),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ] else if (_tabIndex == 1) ...[
                      SizedBox(height: gapHistoryTop),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(16, 0, 16, _contentBottomSafe),
                          child: hist.HistoryPanel(
                            items: _ctrl.history,
                            onRefresh: () => _ctrl.loadHistory(),
                          ),
                        ),
                      ),
                    ] else ...[
                      SizedBox(height: gapHistoryTop),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(0, 0, 0, _contentBottomSafe),
                          child: const ReferralsTab(),
                        ),
                      ),
                    ],
                  ],
                ),

                BigBallOverlay(
                  number: _ctrl.currentBigBall,
                  digits: uiDigits,
                ),

                Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 500),
                      switchInCurve: Curves.easeOut,
                      switchOutCurve: Curves.easeIn,
                      transitionBuilder: (child, animation) {
                        final offsetAnimation = Tween<Offset>(
                          begin: const Offset(0.0, 0.3),
                          end: Offset.zero,
                        ).animate(
                          CurvedAnimation(
                            parent: animation,
                            curve: Curves.easeOut,
                          ),
                        );
                        return FadeTransition(
                          opacity: animation,
                          child: SlideTransition(
                            position: offsetAnimation,
                            child: child,
                          ),
                        );
                      },
                      child: _gold
                          ? const SizedBox.shrink()
                          : _buildBottomButtons(),
                    ),
                  ),
                ),

                if (_tabIndex == 0 && !_gold)
                  Positioned(
                    right: 16,
                    bottom: _contentBottomSafe,
                    child: const SocialDockWithLabel(),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}


                   
  Widget _buildBottomButtons() {
    if (_tabIndex != 0) return const SizedBox.shrink();
    if (_hydrating) return const SizedBox.shrink();

    final subs = context.watch<SubscriptionProvider>();
    final isPremium = subs.isPremium;
    // El usuario puede reservar si tiene plan activo con suficientes dígitos
    final canReserve = isPremium && (subs.maxDigits ?? 0) >= uiDigits;

    // Mientras carga la suscripción: mostrar JUGAR (preview local)
    if ((subs.loading || subs.activating) && !canReserve) {
      if (!_ctrl.hasPlayedOnce) {
        return PlayButton(
          onPressed: () async {
            if (!_ctrl.animating && !_ctrl.saving) {
              await _ctrl.generateLocalPreview();
            }
          },
          key: const ValueKey('play_loading'),
        );
      }
      return const SizedBox.shrink();
    }

    // Sin plan suficiente: solo preview local, sin reservar
    if (!canReserve) {
      return PlayButton(
        onPressed: () async {
          if (!_ctrl.animating && !_ctrl.saving) {
            await _ctrl.generateLocalPreview();
          }
        },
        key: ValueKey('play_locked_$uiDigits'),
      );
    }

    // Con plan: flujo completo (JUGAR → ver números → RESERVAR)
    if (_ctrl.showFinalButtons) {
      if (_ctrl.reserving) return const SizedBox.shrink();
      if (_ctrl.hasAddedFinal) return const SizedBox.shrink();

      return ActionButtons(
        onAdd: () async {
          final out = await _ctrl.add();
          if (!mounted || out.code == 'BUSY') return;

          if (out.ok) {
            if (out.code == 'REPLACED' && out.message != null) {
              await _showInfo(out.message!);
            } else {
              await _showReserveSuccessDialog(completed: out.gameCompleted);
            }
          } else {
            final code = out.code ?? '';
            final msg = out.message ?? 'No se pudo guardar la selección.';

            if (code == 'CONFLICT' || code == 'GAME_SWITCHED') {
              await _showWarn(msg);
              if (!mounted) return;
              _ctrl.resetToInitial();
              setState(() {});
              await _ctrl.openFreshGame();
              return;
            } else if (code == 'UNAUTHORIZED' || code == 'UNAUTHENTICATED' || code == 'TOKEN_EXPIRED') {
              final nav = Navigator.of(context, rootNavigator: true);
              await _showError(msg);
              if (!mounted) return;
              nav.pushNamedAndRemoveUntil('/login', (_) => false);
            } else {
              await _showError(msg);
            }
          }
        },
        onRetry: () async => _ctrl.retry(),
        isSaving: _ctrl.saving,
        isPremium: true,
        onGoPro: () => Navigator.pushNamed(context, '/pro'),
      );
    }

    if (!_ctrl.hasPlayedOnce) {
      return PlayButton(
        onPressed: () async {
          if (!_ctrl.animating && !_ctrl.saving) {
            final result = await _ctrl.play();
            if (mounted && result == GenerateState.error) {
              await _showError(_ctrl.playErrorMessage);
            }
          }
        },
        key: const ValueKey('play_pro'),
      );
    }

    return const SizedBox.shrink();
  }

  Future<void> _showError(String msg) async {
    if (!mounted) {
      return;
    }
    await AppDialogs.error(context: context, title: 'Error', message: msg);
  }

  Future<void> _showSuccess(String msg, {String title = '¡Listo!'}) async {
    if (!mounted) return;
    await AppDialogs.success(
      context: context,
      title: title,
      message: msg,
      okText: 'OK',
    );
  }

  // ignore: unused_element
  Future<void> _showInfo(String msg) async {
    if (!mounted) return;
    await AppDialogs.success(
      context: context,
      title: 'Información',
      message: msg,
      okText: 'OK',
    );
  }

  Future<void> _showWarn(String msg) async {
    if (!mounted) return;
    await AppDialogs.warning(context: context, title: 'Aviso', message: msg);
  }

Future<void> _checkNotifications() async {
  final notifs = await _ctrl.fetchWinnerNotificationsOnce();
  if (!mounted || notifs.isEmpty) return;

  final shownIds = <int>[];

  for (final n in notifs) {
    if (!mounted) return;

    final id = n['id'] as int?;
    final gameId = n['game_id'];

    final rawWinning = (n['winning_number'] ?? '').toString();

    // ================= CÁLCULO ROBUSTO DE DÍGITOS =================
    // Primero intentar leer del payload de la notificación
    final notifDigits = n['digits'] as int?;
    int digits = notifDigits ?? 3;

    if (notifDigits == null) {
      // 1) Intentar usar la info del historial de ese mismo juego
      Map<String, dynamic>? histItem;
      for (final h in _ctrl.history) {
        final gidNum = (h['game_id'] ?? h['id']) as num?;
        if (gidNum != null && gidNum.toInt() == gameId) {
          histItem = h as Map<String, dynamic>;
          break;
        }
      }

      if (histItem != null) {
        final histWin = histItem['winning_number'];
        final rawNums = (histItem['numbers'] as List?) ?? const [];

        int inferred = 2;

        if (histWin != null) {
          final len = histWin.toString().length;
          if (len > inferred) inferred = len;
        }

        for (final x in rawNums) {
          final len = x.toString().length;
          if (len > inferred) inferred = len;
        }

        if (inferred < 2) inferred = 2;
        if (inferred > 6) inferred = 6;

        digits = inferred;
      } else {
        final len = rawWinning.replaceAll('-', '').length;
        if (len >= 5) {
          digits = 5;
        } else if (len == 4) {
          digits = 4;
        } else if (len <= 2) {
          digits = 2;
        } else {
          digits = 3;
        }
      }
    }

    final wn = int.tryParse(rawWinning) ?? 0;

String numStr;
if (digits == 5) {
  final s = wn.toString().padLeft(5, '0');   // 00000..99999
  numStr = '${s.substring(0, 4)}-${s.substring(4)}'; // 1234-5
} else {
  numStr = wn.toString().padLeft(digits, '0'); // 000 / 0000
}

    // =============================================================

    final kind = (n['kind'] ?? '').toString();

    if (kind == 'you_won') {
      await AppDialogs.success(
        context: context,
        title: '🏆 ¡Fuiste el ganador del juego #$gameId!',
        message: 'Ganaste con el número $numStr',
        okText: '¡Genial!',
      );
    } else {
      await AppDialogs.success(
        context: context,
        title: '🎉 ¡Resultado del juego #$gameId!',
        message: 'El número ganador es $numStr',
        okText: 'OK',
      );
    }

    // 👇 Al anunciarse el ganador, dejamos el "Juego actual" en estado inicial
    if (mounted) {
      _ctrl.resetToInitial(); // limpia flags y deja visible el botón "JUGAR"
      setState(() {});        // fuerza el rebuild de la pantalla
    }

    if (id != null) shownIds.add(id);
  }

  // (Opcional) marcar como leídas en backend:
  // await _gamesApi.markNotificationsRead(ids: shownIds, token: _ctrl.authToken);
}


  Future<void> _checkScheduleNotice() async {
    // 1) Intenta desde listado (notifs normales)
    var item = await _ctrl.fetchScheduleFromListOnce();

    // 2) Si no hay, intenta el peek (programación “silenciosa”)
    item ??= await _ctrl.peekScheduleOnce();

    if (!mounted || item == null) return;

    // Construimos una clave única de esta programación.
    // Preferimos ID; si no viene, usamos game_id + fecha/hora + título/cuerpo.
    final scheduleKey = [
      (item['id'] ?? '').toString(),
      (item['game_id'] ?? '').toString(),
      (item['scheduled_at'] ?? item['when'] ?? '').toString(),
      (item['title'] ?? '').toString(),
      (item['body'] ?? '').toString(),
    ].join('|');

    // Si ya se mostró esta programación, no la muestres de nuevo.
    final lastKey = await _getLastScheduleKey();
    if (lastKey == scheduleKey) {
      _scheduleShownOnce = true; // evita reintentos en este ciclo
      // (opcional) si vino con id, márcala leída en backend
      final nid = int.tryParse((item['id'] ?? '').toString());
      if (nid != null) {
        await _ctrl.markReadIds([nid]);
      }
      return;
    }

    // Mostrar alerta
    final title = (item['title'] ?? '¡Juego programado!').toString();
    final body = (item['body'] ?? '').toString();
    if (!mounted) return;
    await AppDialogs.success(
      context: context,
      title: title,
      message: body,
      okText: 'OK',
    );

    // Marcar como mostrada (en memoria y persistente)
    _scheduleShownOnce = true;
    await _setLastScheduleKey(scheduleKey);

    // Si la notificación tiene id, márcala como leída
    final nid = int.tryParse((item['id'] ?? '').toString());
    if (nid != null) {
      await _ctrl.markReadIds([nid]);
    }
  }

  /// Gold se elige en el mismo selector y se juega en esta misma pantalla.
  bool _gold = false;

  void _onModeSelected(int mode) {
    if (mode == _GameModeSelector.gold) {
      setState(() => _gold = true);
      return;
    }
    setState(() => _gold = false);
    _onDigitsChanged(mode);
  }

  /// Selector, pestañas y contenido cuando está elegido Gold.
  Widget _goldBody(int uiDigits, int maxDigits) {
    final header = Column(
      children: [
        Center(
          child: _GameModeSelector(
            digits: _GameModeSelector.gold,
            maxDigits: maxDigits,
            disabled: false,
            onChanged: _onModeSelected,
          ),
        ),
        const SizedBox(height: 10),
        tabs.SelectionTabs(
          index: _tabIndex,
          historyUnlocked: true, // el historial de Gold no necesita plan
          onHistoryLocked: _openSubscriptionSheet,
          onChanged: (i) async {
            setState(() => _tabIndex = i);
            if (i == 2) await context.read<ReferralProvider>().load();
          },
        ),
      ],
    );
    if (_tabIndex == 2) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: header,
          ),
          const Expanded(child: ReferralsTab()),
        ],
      );
    }
    return GoldPlayView(
      onBalanceUsed: () => context.read<ReferralProvider>().load(refresh: true),
      key: ValueKey('gold-$_tabIndex'),
      header: header,
      historyOnly: _tabIndex == 1,
    );
  }

  Future<void> _openSubscriptionSheet() async {
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => const SubscriptionSheet(), // 👈 AQUÍ EL CAMBIO
    );
  }

  Future<void> _openNotifications() async {
    if (!mounted) return;

    _dialogBusy = true;
    try {
      // 1) Carga
      await _ctrl.loadNotifications();

      // 2) Marca TODAS las no leídas como leídas
      await _ctrl.markUnreadAsRead();

      // 👇 chequeo extra ANTES de usar context
      if (!mounted) return;

      // 3) Muestra tu UI de notificaciones (sheet o pantalla)
      await showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        builder: (_) {
          final items = _ctrl.notifications;
          return NotificationsBottomSheet(items: items);
        },
      );
    } finally {
      _dialogBusy = false;
    }
  }

  bool _isCurrentGameClosed() {
    final gid = _ctrl.gameId;
    if (gid == null) return false;

    for (final m in _ctrl.history) {
      final mid = (m['game_id'] as num?)?.toInt();
      if (mid != gid) continue;

      final status = (m['status'] ?? m['result'] ?? '')
          .toString()
          .toLowerCase();
      final hasWinner =
          m['winning_number'] != null ||
          status.contains('closed') ||
          status.contains('completed') ||
          status.contains('perdido') ||
          status.contains('ganado');

      return hasWinner;
    }
    return false;
  }

  Future<String?> _getLastScheduleKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('last_schedule_key');
  }

  Future<void> _setLastScheduleKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_schedule_key', key);
  }
}

// Banner CTA que ve el usuario sin suscripción en lugar del tile de referidos
class _ReferralCTABanner extends StatelessWidget {
  final VoidCallback? onTap;
  const _ReferralCTABanner({this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF1A1A1A), Color(0xFF2C2200)],
          ),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFD4AF37), width: 1.2),
          boxShadow: const [
            BoxShadow(color: Color(0x44D4AF37), blurRadius: 10, offset: Offset(0, 3)),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: const BoxDecoration(
                color: Color(0xFFD4AF37),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.workspace_premium, color: Color(0xFF1A1A1A), size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  Text(
                    '¡Gana dinero refiriendo amigos!',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14,
                      color: Color(0xFFD4AF37),
                    ),
                  ),
                  SizedBox(height: 3),
                  Text(
                    'Suscríbete y obtén tu código para ganar comisiones por cada persona que invites.',
                    style: TextStyle(
                      fontSize: 12,
                      color: Color(0xFFBBB),
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFD4AF37),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'Ver planes',
                style: TextStyle(
                  color: Color(0xFF1A1A1A),
                  fontWeight: FontWeight.w800,
                  fontSize: 11,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Badge que aparece debajo de la AppBar cuando el usuario está en modo prueba
class _TrialBadge extends StatelessWidget {
  final VoidCallback? onTap;
  const _TrialBadge({this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF26C6DA), Color(0xFF0097A7)],
          ),
          borderRadius: BorderRadius.circular(12),
          boxShadow: const [
            BoxShadow(
              color: Color(0x5526C6DA),
              blurRadius: 12,
              offset: Offset(0, 3),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(Icons.card_giftcard_rounded, size: 18, color: Colors.white),
            SizedBox(width: 6),
            Text(
              'PRUEBA ACTIVA',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 12,
                letterSpacing: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Banner informativo que reemplaza el tile de referidos en modo prueba
class _TrialInfoBanner extends StatelessWidget {
  const _TrialInfoBanner();

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFE0F7FA), Color(0xFFB2EBF2)],
        ),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF26C6DA), width: 1.2),
        boxShadow: const [
          BoxShadow(color: Color(0x2226C6DA), blurRadius: 8, offset: Offset(0, 2)),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: const BoxDecoration(
              color: Color(0xFF0097A7),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.card_giftcard_rounded, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                Text(
                  'Estás en modo prueba',
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 14,
                    color: Color(0xFF006064),
                  ),
                ),
                SizedBox(height: 3),
                Text(
                  'El programa de referidos está disponible para usuarios con suscripción activa pagada.',
                  style: TextStyle(
                    fontSize: 12,
                    color: Color(0xFF00838F),
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProBadge extends StatelessWidget {
  final VoidCallback? onTap;
  const _ProBadge({this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFD4AF37), Color(0xFFA07800)],
          ),
          borderRadius: BorderRadius.circular(12),
          boxShadow: const [
            BoxShadow(
              color: Color(0x55D4AF37),
              blurRadius: 12,
              offset: Offset(0, 3),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(Icons.workspace_premium, size: 18, color: Color(0xFF0A0A0A)),
            SizedBox(width: 6),
            Text(
              'PRO ACTIVO',
              style: TextStyle(
                color: Color(0xFF0A0A0A),
                fontWeight: FontWeight.w900,
                fontSize: 12,
                letterSpacing: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GameModeSelector extends StatefulWidget {
  final int digits;
  final int maxDigits;
  final bool disabled;
  final ValueChanged<int> onChanged;

  /// Valor del menú para Gold.
  static const gold = 0;

  const _GameModeSelector({
    required this.digits,
    required this.maxDigits,
    required this.disabled,
    required this.onChanged,
  });

  @override
  State<_GameModeSelector> createState() => _GameModeSelectorState();
}

class _GameModeSelectorState extends State<_GameModeSelector> {
  static const gold = _GameModeSelector.gold;

  @override
  void initState() {
    super.initState();
    PlayModes.closed.addListener(_followOpenMode);
    _sync();
    // El administrador puede cambiarlo en cualquier momento
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _sync());
  }

  Timer? _timer;

  Future<void> _sync() => PlayModes.refresh().then((_) => _followOpenMode());

  @override
  void dispose() {
    _timer?.cancel();
    PlayModes.closed.removeListener(_followOpenMode);
    super.dispose();
  }

  /// Si lo que se está viendo quedó bloqueado, pasa a una modalidad abierta.
  void _followOpenMode() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.disabled) return;
      final closed = PlayModes.closed.value;
      if (!closed.contains(widget.digits)) return;
      final plan = [gold, 2, 3, if (widget.maxDigits >= 4) 4, if (widget.maxDigits >= 5) 5];
      for (final m in plan) {
        if (!closed.contains(m)) return widget.onChanged(m);
      }
    });
  }

  String _label(int d) => switch (d) {
    2 => '2 Cifras',
    3 => '3 Cifras',
    4 => '4 Cifras',
    5 => 'Quinta',
    gold => 'Gold',
    _ => '$d Cifras',
  };

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: PlayModes.closed,
    builder: (context, closed, _) => _menu(closed),
  );

  Widget _menu(Set<int> closed) {
    final digits = widget.digits;
    final disabled = widget.disabled;
    // Gold no necesita plan
    final entries = [
      gold,
      2,
      3,
      if (widget.maxDigits >= 4) 4,
      if (widget.maxDigits >= 5) 5,
    ];

    return PopupMenuButton<int>(
      enabled: !disabled,
      onOpened: PlayModes.refresh,
      onSelected: widget.onChanged,
      offset: const Offset(0, 44),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Color(0xFF4A4228)),
      ),
      color: Colors.white,
      itemBuilder: (_) => entries
          .map(
            (d) => PopupMenuItem<int>(
              value: d,
              enabled: !closed.contains(d),
              child: Row(
                children: [
                  if (d == digits)
                    const Padding(
                      padding: EdgeInsets.only(right: 8),
                      child: Icon(Icons.check, size: 16, color: Color(0xFFD4AF37)),
                    )
                  else
                    const SizedBox(width: 24),
                  if (closed.contains(d))
                    const Padding(
                      padding: EdgeInsets.only(right: 6),
                      child: Icon(Icons.lock_outline, size: 15, color: Color(0xFF8A8A8A)),
                    ),
                  Text(
                    _label(d),
                    style: TextStyle(
                      color: closed.contains(d)
                          ? const Color(0xFF8A8A8A)
                          : d == digits
                          ? const Color(0xFFB8860B)
                          : const Color(0xFF1A1A1A),
                      fontWeight: d == digits ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          )
          .toList(),
      child: Opacity(
        opacity: disabled ? 0.5 : 1.0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: const Color(0xFFD4AF37), width: 1.5),
            boxShadow: const [
              BoxShadow(
                color: Color(0x22D4AF37),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.casino_outlined, size: 15, color: Color(0xFFB8860B)),
              const SizedBox(width: 6),
              Text(
                _label(digits),
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  color: Color(0xFF6B4E00),
                  letterSpacing: 0.3,
                ),
              ),
              const SizedBox(width: 4),
              const Icon(Icons.keyboard_arrow_down_rounded,
                  size: 18, color: Color(0xFFB8860B)),
            ],
          ),
        ),
      ),
    );
  }
}

class _SocialHintBubble extends StatelessWidget {
  final String text;
  final VoidCallback? onClose;
  const _SocialHintBubble({required this.text, this.onClose});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bg = theme.colorScheme.surface.withValues(alpha: 0.98);
    final border = theme.colorScheme.outlineVariant.withValues(alpha: 0.35);

    return Material(
      color: bg,
      elevation: 3,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 280),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.campaign, size: 18),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                text,
                style: const TextStyle(fontSize: 12.5, height: 1.25),
              ),
            ),
            const SizedBox(width: 6),
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: onClose,
              child: const Padding(
                padding: EdgeInsets.all(4),
                child: Icon(Icons.close, size: 16),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
