import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:base_app/balance/balance_cards.dart';
import 'package:provider/provider.dart';
import 'package:base_app/presentation/providers/referral_provider.dart';
import 'package:base_app/presentation/widgets/referrals/referral_kpis.dart';

class ReferralsTab extends StatelessWidget {
  const ReferralsTab({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<ReferralProvider>(
      builder: (_, p, __) {
        if (p.loading && p.items.isEmpty) {
          return const Center(child: CircularProgressIndicator());
        }

        return RefreshIndicator(
          onRefresh: () => p.load(refresh: true),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 80),
            children: [
              // KPIs SOLO con contadores (no montos)
              ReferralKpis(
                total: p.total,
                activos: p.activos,
                inactivos: p.inactivos,
              ),

              const SizedBox(height: 4),
              // Pagar suscripción con saldo solo en la web: en Android Google Play
              // exige su propio sistema de cobro para las suscripciones.
              if (kIsWeb)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: UseBalanceCard(onChanged: () => p.load(refresh: true)),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  'Últimos referidos',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 8),

              if (p.items.isEmpty && !p.loading) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 24,
                  ),
                  child: Text(
                    'Aún no tienes referidos.',
                    style: Theme.of(
                      context,
                    ).textTheme.bodyMedium?.copyWith(color: Colors.black54),
                  ),
                ),
              ] else ...[
                ...p.items.map(
                  (e) => ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 2,
                    ),
                    leading: const CircleAvatar(child: Icon(Icons.person)),
                    title: Text(e.referredName ?? e.referredEmail ?? 'Usuario'),
                    subtitle: Text(
                      'Estado: ${_humanStatus(e.status)} • ${_fmt(e.createdAt)}',
                    ),
                    trailing: _ProBadgeMini(active: e.proActive),
                  ),
                ),
              ],

              if (p.loading) ...[
                const SizedBox(height: 12),
                const Center(child: CircularProgressIndicator()),
              ],

              const SizedBox(height: 16),
            ],
          ),
        );
      },
    );
  }

  // Helpers para mostrar estado y fecha
  static String _humanStatus(String raw) {
    switch (raw) {
      case 'converted':
        return 'Convertido';
      case 'registered':
        return 'Registrado';
      case 'pending':
        return 'Pendiente';
      case 'blocked':
        return 'Bloqueado';
      case 'spam':
        return 'Spam';
      default:
        return raw;
    }
  }

  static String _fmt(DateTime? d) {
    if (d == null) return '—';
    final dd = d.day.toString().padLeft(2, '0');
    final mm = d.month.toString().padLeft(2, '0');
    final yyyy = d.year.toString();
    return '$dd/$mm/$yyyy';
  }
}

class _ProBadgeMini extends StatelessWidget {
  final bool active;
  const _ProBadgeMini({required this.active});

  @override
  Widget build(BuildContext context) {
    final color = active ? Colors.green : Colors.grey;
    final text = active ? 'PRO' : 'No PRO';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontWeight: FontWeight.w700,
          color: color,
          fontSize: 12,
        ),
      ),
    );
  }
}
