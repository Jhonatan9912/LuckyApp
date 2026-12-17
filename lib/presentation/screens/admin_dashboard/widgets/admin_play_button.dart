import 'package:flutter/material.dart';

/// Acceso del administrador a la pantalla de juego.
class AdminPlayButton extends StatelessWidget {
  final VoidCallback onPressed;
  const AdminPlayButton({super.key, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return FilledButton.icon(
      onPressed: onPressed,
      icon: const Icon(Icons.casino_outlined),
      label: const Text('Jugar'),
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFFD4AF37),
        foregroundColor: const Color(0xFF1A1300),
        minimumSize: const Size.fromHeight(56),
        textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    );
  }
}
