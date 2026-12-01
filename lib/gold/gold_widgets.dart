// Piezas visuales de Gold. Toman los colores del tema, así que se ven bien en
// la app (clara) y en la web (oscura).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:base_app/core/ui/dialogs.dart';

import 'gold_api.dart';

const goldAccent = Color(0xFFD4AF37);
const goldInk = Color(0xFF14213D);
const goldGreen = Color(0xFF15803D);
const goldRed = Color(0xFFC62828);
const goldOrange = Color(0xFFB45309);

const goldNoPrizeWarning =
    'Si no pagas, tus números no participan: aunque salgan ganadores, '
    'no recibirás el premio.';

class GoldBox extends StatelessWidget {
  final Widget child;
  final Color? tint;
  const GoldBox({super.key, required this.child, this.tint});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: tint?.withValues(alpha: 0.12) ?? theme.colorScheme.surface,
        border: Border.all(color: (tint ?? goldAccent).withValues(alpha: 0.45)),
      ),
      child: child,
    );
  }
}

class GoldStatusChip extends StatelessWidget {
  final String status;
  const GoldStatusChip(this.status, {super.key});

  @override
  Widget build(BuildContext context) {
    final (label, color, icon) = switch (status) {
      'approved' => ('Reservado', goldGreen, Icons.check_circle_rounded),
      'rejected' => ('Rechazado', goldRed, Icons.cancel_rounded),
      _ => ('Pendiente de pago', goldOrange, Icons.schedule_rounded),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: Colors.white),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class GoldBalls extends StatelessWidget {
  final List<dynamic> numbers;
  final double size;
  const GoldBalls(this.numbers, {super.key, this.size = 44});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final n in numbers)
          Container(
            width: size,
            height: size,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                colors: [Color(0xFFF6E27A), goldAccent],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
            ),
            child: Text(
              goldNumber(n as num),
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                color: const Color(0xFF1A1300),
                fontSize: size * 0.38,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
      ],
    );
  }
}

/// Lo que paga cada premio, en grande.
class GoldPrizeCard extends StatelessWidget {
  final List<int> prizes;
  const GoldPrizeCard(this.prizes, {super.key});

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF1A1300);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        gradient: const LinearGradient(
          colors: [Color(0xFFF6E27A), goldAccent],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Column(
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.emoji_events_rounded, color: ink, size: 20),
              const SizedBox(width: 6),
              Text(
                prizes.length == 1 ? 'Premio' : 'Premios',
                style: const TextStyle(color: ink, fontWeight: FontWeight.w800),
              ),
            ],
          ),
          if (prizes.length == 1)
            // Un premio largo se encoge en vez de cortarse
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                goldMoney(prizes.first),
                maxLines: 1,
                style: const TextStyle(
                  color: ink,
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
          for (var i = 0; prizes.length > 1 && i < prizes.length; i++)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                // Franja clara para que cada premio se lea por separado
                color: const Color(0xFFFFF8DC),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      goldPlaces[i],
                      style: const TextStyle(
                        color: ink,
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 3,
                    // Un premio largo se encoge en vez de cortarse
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        goldMoney(prizes[i]),
                        maxLines: 1,
                        style: TextStyle(
                          color: ink,
                          fontSize: i == 0 ? 28 : 22,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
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

/// A dónde y cuánto consignar, en grande.
class GoldPaymentCard extends StatelessWidget {
  final Map<String, dynamic> payment;
  final int total;
  const GoldPaymentCard({
    super.key,
    required this.payment,
    required this.total,
  });

  @override
  Widget build(BuildContext context) {
    const soft = TextStyle(color: Color(0xFFD9DDE8), fontSize: 13);
    final number = '${payment['number']}';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: goldInk,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: goldAccent, width: 2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Para jugar debes consignar', style: soft),
          Text(
            goldMoney(total),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 32,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '${payment['title']}',
            style: const TextStyle(
              color: goldAccent,
              fontSize: 16,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 4),
          Text('${payment['label']}', style: soft),
          Row(
            children: [
              Expanded(
                // Un número largo se encoge en vez de cortarse
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: SelectableText(
                    number,
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 28,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1,
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Copiar',
                icon: const Icon(Icons.copy_rounded, color: goldAccent),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: number));
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showAppSnackBar(const SnackBar(content: Text('Copiado')));
                },
              ),
            ],
          ),
          Text('A nombre de ${payment['holder']}', style: soft),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFFFFF3CD),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.warning_amber_rounded, color: goldOrange),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    goldNoPrizeWarning,
                    style: TextStyle(
                      color: Color(0xFF4A3000),
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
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

/// Cuadro del 00 al 99. Solo se pueden tocar los disponibles.
class GoldNumberGrid extends StatelessWidget {
  final Set<int> available;
  final Set<int> required;
  final Set<int> selected;
  final ValueChanged<int> onTap;
  const GoldNumberGrid({
    super.key,
    required this.available,
    required this.required,
    required this.selected,
    required this.onTap,
  });

  /// En celular, celdas grandes; en pantallas anchas, el cuadro de 10 x 10.
  static int columnsFor(double width) =>
      width >= 540 ? 10 : (width >= 400 ? 8 : 5);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, box) => GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: 100,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columnsFor(box.maxWidth),
          mainAxisSpacing: 6,
          crossAxisSpacing: 6,
          mainAxisExtent: 44,
        ),
        itemBuilder: (context, n) {
          final isSelected = selected.contains(n);
          final free = available.contains(n);
          return Semantics(
            button: true,
            enabled: free,
            selected: isSelected,
            child: InkWell(
              key: ValueKey('gold-$n'),
              borderRadius: BorderRadius.circular(10),
              onTap: free ? () => onTap(n) : null,
              child: Container(
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  color: isSelected
                      ? goldAccent
                      : scheme.onSurface.withValues(alpha: free ? 0.03 : 0.08),
                  border: Border.all(
                    width: required.contains(n) ? 2.5 : 1,
                    color: free
                        ? goldAccent
                        : scheme.onSurface.withValues(alpha: 0.08),
                  ),
                ),
                child: Text(
                  goldNumber(n),
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    decoration: free ? null : TextDecoration.lineThrough,
                    color: isSelected
                        ? const Color(0xFF1A1300)
                        : scheme.onSurface.withValues(alpha: free ? 1 : 0.3),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
