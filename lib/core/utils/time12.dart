// Horas siempre de 1 a 12 con a. m. / p. m. El servidor las guarda en 24 horas
// ("19:00"); esto solo cambia cómo se escogen y se muestran.
import 'package:flutter/material.dart';

String formatTimeOfDay12(TimeOfDay t) {
  final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final minute = t.minute.toString().padLeft(2, '0');
  return '$hour:$minute ${t.hour < 12 ? 'a. m.' : 'p. m.'}';
}

/// "19:00" o "19:00:00" → "7:00 p. m.". Si no se entiende, la deja igual.
String formatTime12(String raw) {
  final match = RegExp(r'^(\d{1,2}):(\d{2})(?::\d{2}(?:\.\d+)?)?$')
      .firstMatch(raw.trim());
  if (match == null) return raw;
  final hour = int.parse(match[1]!);
  final minute = int.parse(match[2]!);
  if (hour > 23 || minute > 59) return raw;
  return formatTimeOfDay12(TimeOfDay(hour: hour, minute: minute));
}

/// Selector de hora con a. m. / p. m. (el de "es" usa 24 horas).
Future<TimeOfDay?> showTimePicker12({
  required BuildContext context,
  required TimeOfDay initialTime,
}) {
  return showTimePicker(
    context: context,
    initialTime: initialTime,
    helpText: 'Hora del sorteo: revisa si es a. m. o p. m.',
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: false),
      child: Localizations.override(
        context: context,
        locale: const Locale('es', 'US'),
        child: child,
      ),
    ),
  );
}
