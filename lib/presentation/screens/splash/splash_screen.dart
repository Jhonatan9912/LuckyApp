// lib/presentation/screens/splash/splash_screen.dart
import 'dart:async' show unawaited; // <- para usar unawaited

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:base_app/web/screens/web_splash_view.dart';
import 'package:base_app/web/web_shell.dart' show kWebPublicRoutes, webRouteTracker;
import 'package:base_app/data/session/session_manager.dart';
import 'package:base_app/core/services/secure_storage.dart';
import 'package:base_app/data/api/auth_api.dart';

import 'package:provider/provider.dart';
import 'package:base_app/presentation/providers/subscription_provider.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    // ModalRoute.of(context) no se puede usar dentro de initState: en debug
    // lanza un error y la app se queda cargando.
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  Future<void> _bootstrap() async {
    // Capturamos todo lo que usa context ANTES de los awaits
    final navigator = Navigator.of(context, rootNavigator: true);
    final authApi = context.read<AuthApi>();
    final session = context.read<SessionManager>();
    final subs = context.read<SubscriptionProvider>();
    final splashRoute = ModalRoute.of(context);

    // Pequeña pausa estética
    await Future.delayed(const Duration(milliseconds: 400));

    // 1) Token (con migración desde SecureStorage si hace falta)
    String? token = await session.getToken();
    if (token == null || token.isEmpty) {
      final secure = await SecureStorage.getToken();
      if (secure != null && secure.isNotEmpty) {
        await session.saveSession(token: secure);
        token = secure;
      }
    }

    // Si no hay token -> login
    if (token == null || token.isEmpty) {
      // En web se puede entrar por un enlace directo a una pantalla PÚBLICA
      // (ej. /#/registro): se respeta y solo se quita el splash. Cualquier otra
      // (panel, admin) exige sesión: se limpia todo y se va al login.
      if (kIsWeb && splashRoute != null && !splashRoute.isCurrent) {
        if (kWebPublicRoutes.contains(webRouteTracker.current.value)) {
          navigator.removeRoute(splashRoute);
        } else {
          navigator.pushNamedAndRemoveUntil('/login', (_) => false);
        }
        return;
      }
      navigator.pushReplacementNamed('/login');
      return;
    }

    // 2) Validar perfil y refrescar suscripción SIN bloquear la UI si falla
    int? roleId;
    try {
      final me = await authApi.me(token).timeout(const Duration(seconds: 12));
      roleId = (me['role_id'] as num?)?.toInt();
      final userId = (me['id'] as num?)?.toInt();
      await session.saveSession(roleId: roleId, userId: userId);

      // refresco de suscripciones sin romper el flujo si falla
      unawaited(subs.refresh(force: true));
    } catch (_) {
      // limpiamos y vamos a login
      await SecureStorage.clear();
      await session.clear();
      navigator.pushReplacementNamed('/login');
      return;
    }

    // 3) Ruta por rol
    final target = (roleId == 1) ? '/admin' : '/dashboard';
    navigator.pushReplacementNamed(target);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const WebSplashView();
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}
