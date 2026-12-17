import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:base_app/presentation/widgets/app_topbar_actions.dart';
import 'package:base_app/presentation/widgets/wins/win_stars.dart';
import 'package:base_app/presentation/screens/legal/account_privacy_screen.dart';
import '../controller/dashboard_controller.dart'; // 👈 importa el controller
import 'notification_icon.dart';

class DashboardAppBar extends StatelessWidget implements PreferredSizeWidget {
  final VoidCallback onHelp;
  final bool isLoggedIn;
  final Future<void> Function() onLogout;
  final DashboardController ctrl; // 👈 nuevo
  final VoidCallback onBellTap; // 👈 NO nulo

  const DashboardAppBar({
    super.key,
    required this.onHelp,
    required this.isLoggedIn,
    required this.onLogout,
    required this.ctrl,
    required this.onBellTap, // 👈 requerido
  });

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    // Solo si se llegó desde el panel admin. No sirve canPop(): también da true
    // mientras hay una ventana abierta encima.
    final fromAdmin = ModalRoute.of(context)?.isFirst == false;
    return AppBar(
      automaticallyImplyLeading: false,
      // Si se llegó desde el panel admin, hay flecha para volver
      leading: fromAdmin
          ? const BackButton()
          : IconButton(
              icon: const Icon(Icons.help_outline),
              tooltip: 'Ayuda',
              onPressed: onHelp,
            ),
      title: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0.0, end: 1.0),
        duration: const Duration(milliseconds: 800),
        builder: (context, value, child) => Opacity(
          opacity: value,
          child: ShaderMask(
            shaderCallback: (bounds) => const LinearGradient(
              colors: [Color(0xFFD4AF37), Color(0xFFF5C842), Color(0xFFD4AF37)],
            ).createShader(bounds),
            // En celulares angostos se achica en vez de cortarse
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                // Desde el panel admin hay un botón más: título corto
                fromAdmin ? 'Jugar' : 'Sorteo en Vivo',
                style: GoogleFonts.montserrat(
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                  letterSpacing: 0.5,
                ),
              ),
            ),
          ),
        ),
      ),
      backgroundColor: const Color(0xFF0A0A0A),
      elevation: 0,
      centerTitle: true,
      iconTheme: const IconThemeData(color: Color(0xFFD4AF37)),
      actionsIconTheme: const IconThemeData(color: Color(0xFFD4AF37)),
      actions: [
        if (fromAdmin)
          IconButton(
            icon: const Icon(Icons.help_outline),
            tooltip: 'Ayuda',
            onPressed: onHelp,
          ),
        if (isLoggedIn) ...[
          Center(
            child: WinStarsBadge(wins: ctrl.wins, size: 15, showEmpty: true),
          ),
          NotificationIcon(
            unreadCount: ctrl.unreadCount,
            onPressed: onBellTap, // ✅ único onPressed, no nulo
          ),
          IconButton(
            icon: const Icon(Icons.manage_accounts_outlined),
            tooltip: 'Mi cuenta y privacidad',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AccountPrivacyScreen()),
            ),
          ),
          AppTopbarActions(
            onLogout: () async {
              await onLogout();
            },
          ),
        ],
      ],
    );
  }
}
