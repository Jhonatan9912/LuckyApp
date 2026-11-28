// lib/web/player/winner_celebration.dart
//
// Celebración a pantalla completa para quien gana un sorteo.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/web_palette.dart';
import '../widgets/gold_button.dart';
import '../widgets/lottery_ball.dart';

Future<void> showWinnerCelebration(
  BuildContext context, {
  required Object? gameId,
  required String number,
}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.88),
    transitionDuration: const Duration(milliseconds: 400),
    pageBuilder: (_, __, ___) =>
        _WinnerCelebration(gameId: gameId, number: number),
    transitionBuilder: (_, anim, __, child) =>
        FadeTransition(opacity: anim, child: child),
  );
}

class _WinnerCelebration extends StatefulWidget {
  final Object? gameId;
  final String number;

  const _WinnerCelebration({required this.gameId, required this.number});

  @override
  State<_WinnerCelebration> createState() => _WinnerCelebrationState();
}

class _WinnerCelebrationState extends State<_WinnerCelebration>
    with TickerProviderStateMixin {
  late final AnimationController _confetti = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  )..repeat();

  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..forward();

  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _confetti.dispose();
    _enter.dispose();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final ball = (math.min(size.width, size.height) * 0.26).clamp(120.0, 210.0);

    return Material(
      type: MaterialType.transparency,
      child: Stack(
        children: [
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _confetti,
              builder: (_, __) =>
                  CustomPaint(painter: _ConfettiPainter(_confetti.value)),
            ),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ScaleTransition(
                scale: CurvedAnimation(parent: _enter, curve: Curves.elasticOut),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ScaleTransition(
                      scale: Tween(begin: 0.92, end: 1.12).animate(_pulse),
                      child: const Icon(
                        Icons.emoji_events_rounded,
                        size: 92,
                        color: WebPalette.goldLight,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '¡ERES EL GANADOR!',
                      textAlign: TextAlign.center,
                      style: WebPalette.display(
                        size.width < 600 ? 28 : 44,
                        weight: FontWeight.w900,
                        color: WebPalette.goldLight,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '¡Felicidades! Ganaste el juego #${widget.gameId}',
                      textAlign: TextAlign.center,
                      style: WebPalette.body(16, color: Colors.white),
                    ),
                    const SizedBox(height: 22),
                    LotteryBall(number: widget.number, size: ball),
                    const SizedBox(height: 10),
                    Text(
                      'Número ganador: ${widget.number}',
                      style: WebPalette.body(
                        15,
                        weight: FontWeight.w800,
                        color: WebPalette.goldLight,
                      ),
                    ),
                    const SizedBox(height: 26),
                    SizedBox(
                      width: 240,
                      child: GoldButton(
                        label: '¡Genial!',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConfettiPainter extends CustomPainter {
  final double t;
  const _ConfettiPainter(this.t);

  static const _colors = [
    Color(0xFFFFD54F),
    Color(0xFFFFF3C4),
    Color(0xFFFF7043),
    Color(0xFF4FC3F7),
    Color(0xFF81C784),
    Color(0xFFBA68C8),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(7); // posiciones estables entre cuadros
    final paint = Paint();
    for (var i = 0; i < 150; i++) {
      final x = rnd.nextDouble() * size.width;
      final offset = rnd.nextDouble();
      final laps = 1 + rnd.nextInt(2); // entero: el ciclo no salta
      final y = ((offset + t * laps) % 1) * (size.height + 40) - 20;
      final sway = math.sin((t * 4 + offset) * 2 * math.pi) * 14;
      final angle = (t * (2 + rnd.nextInt(4)) + offset) * 2 * math.pi;
      paint.color = _colors[i % _colors.length];

      canvas.save();
      canvas.translate(x + sway, y);
      canvas.rotate(angle);
      canvas.drawRect(
        Rect.fromCenter(center: Offset.zero, width: 9, height: 5),
        paint,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) => old.t != t;
}
