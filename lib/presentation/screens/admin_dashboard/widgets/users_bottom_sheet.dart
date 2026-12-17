import 'package:flutter/material.dart';
import 'package:base_app/core/ui/dialogs.dart'
    as custom; // 👈 usa tus diálogos bonitos
import 'dart:async';

import 'package:base_app/admin_guests/guest_actions.dart';

import 'package:base_app/presentation/widgets/wins/win_stars.dart';

class UsersBottomSheet extends StatefulWidget {
  /// Carga la lista de usuarios.
  final Future<List<UserRow>> Function() loader;
/// Activa/renueva PRO manualmente indicando el product_id (cm_suscripcion / cml_suscripcion).
final Future<Map<String, dynamic>> Function(int userId, String productId)? onManualGrantPro;

  /// Trae la ficha completa de un usuario (datos, referidor y referidos).
  final Future<Map<String, dynamic>> Function(int userId)? onLoadDetail;


  /// Actualiza el rol del usuario en backend. Debe devolver el usuario actualizado.
  /// Si por ahora tu backend solo devuelve {ok:true}, igual funcionará (fallback local).
  final Future<UserRow?> Function(int userId, int newRoleId) onUpdateRole;

  /// Elimina el usuario en backend.
  final Future<void> Function(int userId) onDelete;

  /// Catálogo de roles (id + nombre) para el dropdown.
  final List<RoleItem> roles;

  const UsersBottomSheet({
    super.key,
    required this.loader,
    required this.onUpdateRole,
    required this.onDelete,
    this.roles = const [
      RoleItem(id: 1, name: 'Administrador'),
      RoleItem(id: 2, name: 'Usuario'),
    ],
    this.onManualGrantPro, // 👈 agrega esta línea
    this.onLoadDetail,
  });


  @override
  State<UsersBottomSheet> createState() => _UsersBottomSheetState();
}

class _UsersBottomSheetState extends State<UsersBottomSheet> {
  List<UserRow> _all = [];
  String _q = '';
  bool? _guests; // null: todos; false: registrados; true: sin registrar
  bool _loading = true;

  int? _editingUserId; // id del usuario en edición (null si ninguno)
  int? _tempRoleId; // rol seleccionado temporalmente
  bool _saving = false; // evita taps dobles durante guardado
  int? _deletingId;
  String _prettyError(Object e) {
    final s = e.toString();
    final cleaned = s.startsWith('Exception: ') ? s.substring(11) : s;
    return cleaned.replaceAll(r'\n', '\n').replaceAll(r'\"', '"');
  }
Future<String?> _pickPlanDialog(BuildContext context, UserRow u) async {
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      return SimpleDialog(
        title: Text('Elegir plan para ${u.name}'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cm_prueba_2'),
            child: const Text('🎁 Prueba gratuita · 2 cifras · 1 mes · GRATIS'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cm_prueba_3'),
            child: const Text('🎁 Prueba gratuita · 3 cifras · 1 mes · GRATIS'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cm_prueba_4'),
            child: const Text('🎁 Prueba gratuita · 4 cifras · 1 mes · GRATIS'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cm_prueba_5'),
            child: const Text('🎁 Prueba gratuita · Quinta (5 cifras) · 1 mes · GRATIS'),
          ),
          const Divider(),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cms_suscripcion'),
            child: const Text('Starter · 2 cifras · \$10.000 COP'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cml_suscripcion'),
            child: const Text('Lite · 3 cifras · \$20.000 COP'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cm_suscripcion'),
            child: const Text('Completa · 4 cifras · \$60.000 COP'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('cmu_suscripcion'),
            child: const Text('Quinta · 5 cifras · \$100.000 COP'),
          ),
          const Divider(),
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: const Text('Cancelar'),
          ),
        ],
      );
    },
  );
}

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _editingUserId = null; // salir de edición si refrescamos
      _tempRoleId = null;
      _saving = false;
    });
    final data = await widget.loader();
    setState(() {
      _all = data;
      _loading = false;
    });
  }

  void _startEdit(UserRow u) {
    setState(() {
      _editingUserId = u.id;
      _tempRoleId = u.roleId;
      _saving = false;
    });
  }

  void _cancelEdit() {
    setState(() {
      _editingUserId = null;
      _tempRoleId = null;
      _saving = false;
    });
  }

  Future<void> _saveEdit(UserRow u) async {
    if (_tempRoleId == null || _tempRoleId == u.roleId) return;
    setState(() => _saving = true);

    try {
      // 1) Actualizar en backend
      await widget.onUpdateRole(u.id, _tempRoleId!);

      // 2) Salir de edición y recargar desde backend
      _editingUserId = null;
      _tempRoleId = null;
      _saving = false;
      await _refresh();

      if (!mounted) return;

      // 3) Dialog de éxito (custom)
      await custom.AppDialogs.success(
        context: context,
        title: 'Actualizado',
        message: 'El rol de "${u.name}" se actualizó correctamente.',
        okText: 'Aceptar',
      );
    } catch (e) {
      setState(() => _saving = false);
      if (!mounted) return;

      await custom.AppDialogs.error(
        context: context,
        title: 'No se pudo actualizar',
        message: _prettyError(e),
        okText: 'Cerrar',
      );
    }
  }

  Future<void> _confirmDelete(UserRow u) async {
    final ok = await custom.AppDialogs.confirm(
      context: context,
      title: '¿Eliminar a ${u.name}?',
      message:
          'Desaparecerá de la lista y no podrá volver a entrar. Sus juegos '
          'cerrados se conservan en los reportes con su nombre, sin celular. '
          'Si ganó y aún no le has pagado, guarda antes su celular. No se '
          'puede deshacer.',
      okText: 'Sí, eliminar',
      cancelText: 'Cancelar',
      destructive: true,
      icon: Icons.delete_forever,
    );

    if (!mounted || ok != true) return;

    try {
      setState(() => _deletingId = u.id);
      await widget.onDelete(u.id).timeout(const Duration(seconds: 15));

      if (!mounted) return;
      setState(() {
        _all.removeWhere((x) => x.id == u.id);
        _deletingId = null;
      });

      await custom.AppDialogs.success(
        context: context,
        title: 'Eliminado',
        message: 'El usuario fue eliminado correctamente.',
        okText: 'Aceptar',
      );
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _deletingId = null);
      await custom.AppDialogs.error(
        context: context,
        title: 'Sin respuesta',
        message: 'El servidor tardó demasiado al eliminar. Intenta de nuevo.',
        okText: 'Cerrar',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _deletingId = null);
      await custom.AppDialogs.error(
        context: context,
        title: 'No se puede eliminar',
        message: _prettyError(e),
        okText: 'Cerrar',
      );
    }
  }
/// dd/mm/aaaa; "Sin vencimiento" si es 2099 o más; "—" si no hay fecha.
String _fmtDate(String? iso, {bool expiry = false}) {
  final d = DateTime.tryParse(iso ?? '')?.toLocal();
  if (d == null) return '—';
  if (expiry && d.year >= 2099) return 'Sin vencimiento';
  return '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
}

Widget _detailRow(String label, String value) => Padding(
  padding: const EdgeInsets.symmetric(vertical: 3),
  child: Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SizedBox(
        width: 110,
        child: Text(label, style: const TextStyle(color: Colors.black54)),
      ),
      Expanded(child: SelectableText(value.isEmpty ? '—' : value)),
    ],
  ),
);

/// Ficha completa: datos, quién lo refirió y a quién refirió.
Future<void> _openDetail(UserRow u) async {
  final load = widget.onLoadDetail;
  if (load == null) return;
  Map<String, dynamic> d;
  try {
    d = await load(u.id);
  } catch (e) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('No se pudo cargar: $e')),
    );
    return;
  }
  if (!mounted) return;

  final user = Map<String, dynamic>.from(d['user'] as Map? ?? {});
  final by = d['referred_by'] == null
      ? null
      : Map<String, dynamic>.from(d['referred_by'] as Map);
  final referred = ((d['referred'] as List?) ?? const [])
      .map((e) => Map<String, dynamic>.from(e as Map))
      .toList();

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (_, sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            u.name,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),
          _detailRow('Celular', '${user['country_code'] ?? ''} ${user['phone'] ?? ''}'.trim()),
          _detailRow('Correo', '${user['email'] ?? ''}'),
          _detailRow('Código', '${user['public_code'] ?? ''}'),
          _detailRow('Rol', '${user['role'] ?? ''}'),
          _detailRow('Registro', _fmtDate('${user['created_at'] ?? ''}')),
          _detailRow('Suscripción', _subLabel(u)),
          _detailRow('Vence', _fmtDate(u.subscriptionExpiresAt, expiry: true)),
          const SizedBox(height: 14),
          const Text(
            'Referido por',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
          ),
          const SizedBox(height: 4),
          if (by == null)
            const Text('Nadie lo refirió.')
          else ...[
            _detailRow('Nombre', '${by['name'] ?? ''}'),
            _detailRow('Código', '${by['public_code'] ?? ''}'),
            _detailRow('Celular', '${by['phone'] ?? ''}'),
            _detailRow('Fecha', _fmtDate('${by['created_at'] ?? ''}')),
          ],
          const SizedBox(height: 14),
          Text(
            'Personas que refirió (${referred.length})',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
          ),
          const SizedBox(height: 4),
          if (referred.isEmpty)
            const Text('Aún no ha referido a nadie.')
          else
            for (final r in referred)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Text(
                  '${r['name'] ?? ''} · ${r['public_code'] ?? ''} · ${r['phone'] ?? ''}\n'
                  '${_fmtDate('${r['created_at'] ?? ''}')} · ${r['has_active_plan'] == true ? 'Con plan' : 'Sin plan'}',
                ),
              ),
        ],
      ),
    ),
  );
}

Future<void> _grantPro(UserRow u) async {
  // 🔒 Blindaje: solo bloquear si REALMENTE tiene PRO activa
  if (_hasActivePro(u)) {
    await custom.AppDialogs.error(
      context: context,
      title: 'Ya tiene suscripción activa',
      message:
          'El usuario "${u.name}" ya cuenta con una suscripción PRO activa.',
      okText: 'Cerrar',
    );
    return;
  }

  if (widget.onManualGrantPro == null) return;

  // 1) Escoger plan
  final productId = await _pickPlanDialog(context, u);
  if (!mounted || productId == null) return; // canceló

  final bool isTrial = productId.startsWith('cm_prueba');
  final planLabel = switch (productId) {
    'cm_prueba_2'     => 'Prueba gratuita 2 cifras',
    'cm_prueba_3'     => 'Prueba gratuita 3 cifras',
    'cm_prueba_4'     => 'Prueba gratuita 4 cifras',
    'cm_prueba_5'     => 'Prueba gratuita Quinta (5 cifras)',
    'cm_prueba'       => 'Prueba gratuita',
    'cmu_suscripcion' => 'Quinta 5 cifras (100.000)',
    'cm_suscripcion'  => 'Completa 4 cifras (60.000)',
    'cml_suscripcion' => 'Lite 3 cifras (20.000)',
    'cms_suscripcion' => 'Starter 2 cifras (10.000)',
    _                 => 'PRO',
  };

  // 2) Confirmar
  final ok = await custom.AppDialogs.confirm(
    context: context,
    title: isTrial ? 'Activar prueba gratuita' : 'Activar PRO',
    message: isTrial
        ? '¿Quieres activar 30 días GRATIS (todas las cifras) para "${u.name}"?\n\n'
          'Al vencer el mes la suscripción se cancela automáticamente.'
        : '¿Quieres activar o renovar $planLabel por 30 días para "${u.name}"?\n\n'
          'Actívalo solo si ya pagó por fuera de Play Store: si alguien le '
          'invitó, esa persona gana comisión y no se puede deshacer.',
    okText: isTrial ? 'Sí, activar' : 'Sí, ya pagó',
    cancelText: 'Cancelar',
    destructive: false,
    icon: isTrial ? Icons.card_giftcard : Icons.star,
  );

  if (ok != true || !mounted) return;

  try {
    final resp = await widget.onManualGrantPro!(u.id, productId);

    if (!mounted) return;

    final expiresAt = (resp['expiresAt'] as String?) ?? '';

    await custom.AppDialogs.success(
      context: context,
      title: isTrial ? 'Prueba gratuita activada' : 'PRO activado',
      message: expiresAt.isEmpty
          ? 'La suscripción $planLabel se activó/renovó correctamente.'
          : 'La suscripción $planLabel de "${u.name}" está activa hasta:\n$expiresAt',
      okText: 'Aceptar',
    );

    await _refresh();
  } catch (e) {
    if (!mounted) return;
    await custom.AppDialogs.error(
      context: context,
      title: 'No se pudo activar PRO',
      message: _prettyError(e),
      okText: 'Cerrar',
    );
  }
}

Future<void> _showManualProDialog(BuildContext context, UserRow u) async {
  final ok = await custom.AppDialogs.confirm(
    context: context,
    title: 'Activar PRO manual',
    message:
        '¿Deseas activar PRO por 30 días para "${u.name}"?\n\n'
        'Solo debe usarse cuando el usuario pagó por fuera de Play Store.',
    okText: 'Activar',
    cancelText: 'Cancelar',
    destructive: false,
    icon: Icons.workspace_premium,
  );

  if (ok != true) return;

  await _activatePro(u);
}

Future<void> _activatePro(UserRow u) async {
  try {
    // Llamada a tu backend (por ahora SIN endpoint real)
    // Aquí enviamos: userId y 30 días
    await widget.onUpdateRole(
      u.id,
      u.roleId, // no cambia rol, pero lo usamos como transporte
    );

    // ❗ REFRESCA LA LISTA COMPLETA
    await _refresh();

    if (!mounted) return;

    await custom.AppDialogs.success(
      context: context,
      title: 'PRO activado',
      message: 'La suscripción de "${u.name}" fue activada por 30 días.',
      okText: 'Aceptar',
    );
  } catch (e) {
    if (!mounted) return;

    await custom.AppDialogs.error(
      context: context,
      title: 'Error',
      message: _prettyError(e),
      okText: 'Cerrar',
    );
  }
}

  String _subLabel(UserRow u) {
    final s = (u.subscription ?? '').trim();

    // Si el backend ya manda una etiqueta (p.ej. "PRO (vence 2025-09-29)" o "FREE")
    // úsala tal cual, excepto cuando viene "-" que significa "sin suscripción".
    if (s.isNotEmpty && s != '-') return s;

    // Si no hay etiqueta, decide por entitlement
    final ent = (u.subscriptionEntitlement ?? '').trim().toLowerCase();
    if (ent == 'pro') return 'PRO';

    // ⭐ Texto para quienes no tienen suscripción
    return 'GRATIS'; // o 'Sin suscripción' si lo prefieres
  }
  String _statusLabelEs(UserRow u) {
  final raw = (u.subscriptionStatus ?? '').toLowerCase();

  switch (raw) {
    case 'active':
      return 'Activa';
    case 'canceled':
      return 'Cancelada (vigente)';
    case 'expired':
      return 'Vencida';
    case 'grace':
      return 'En período de gracia';
    case 'on_hold':
      return 'En retención';
    case 'paused':
      return 'Pausada';
    case 'revoked':
      return 'Revocada';
    case 'none':
    case '':
      return 'Sin suscripción';
    default:
      // Por si llega algo raro, mostramos el valor crudo
      return u.subscriptionStatus ?? raw;
  }
}

bool _hasActivePro(UserRow u) {
  final status = (u.subscriptionStatus ?? '').toLowerCase();

  // Solo consideramos "PRO activa" cuando el estado es ACTIVE.
  // El backend ya marca EXPPIRED, CANCELED, etc.
  return status == 'active';
}


  /// Cliente sin cuenta: no tiene rol ni plan; solo juega por el administrador.
  Widget _guestCard(UserRow u) => Card(
    margin: const EdgeInsets.symmetric(vertical: 6),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(u.name, style: const TextStyle(fontWeight: FontWeight.bold)),
          Text('📞 ${u.phone} · ${u.code}'),
          const Text(
            'Sin registrar · puede jugar (lo reserva el administrador)',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          if (u.note.isNotEmpty) Text('Nota: ${u.note}'),
          if (u.matchUserId != null)
            Text('Ya creó su cuenta: ${u.matchUserName}'),
          const SizedBox(height: 6),
          Wrap(
            spacing: 4,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.add_circle_outline),
                label: const Text('Reservar'),
                onPressed: () async {
                  await openGuestReserve(
                    context,
                    name: u.name,
                    phone: u.phone,
                    note: u.note,
                  );
                  if (mounted) _refresh();
                },
              ),
              TextButton.icon(
                icon: const Icon(Icons.sticky_note_2_outlined),
                label: const Text('Datos y nota'),
                onPressed: () async {
                  final saved = await editGuest(
                    context,
                    id: u.id,
                    name: u.name,
                    phone: u.phone,
                    note: u.note,
                  );
                  if (saved && mounted) _refresh();
                },
              ),
              if (u.matchUserId != null)
                TextButton.icon(
                  icon: const Icon(Icons.merge_rounded),
                  label: const Text('Pasar a su cuenta'),
                  onPressed: () async {
                    final done = await linkGuest(
                      context,
                      guestId: u.id,
                      guestName: u.name,
                      userId: u.matchUserId!,
                      userName: u.matchUserName ?? '',
                    );
                    if (done && mounted) _refresh();
                  },
                ),
              TextButton.icon(
                icon: const Icon(Icons.delete_outline),
                label: const Text('Eliminar'),
                onPressed: _deletingId == u.id ? null : () => _confirmDelete(u),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final filtered = _all
        .where(
          (u) =>
              (_guests == null || u.isGuest == _guests) &&
              (_q.isEmpty ||
                  u.name.toLowerCase().contains(_q.toLowerCase()) ||
                  u.phone.contains(_q) ||
                  u.code.toLowerCase().contains(_q.toLowerCase()) ||
                  u.role.toLowerCase().contains(_q.toLowerCase())),
        )
        .toList();

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (context, controller) => Material(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 44,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.black12,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Text(
                    'Usuarios',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Refrescar',
                    icon: const Icon(Icons.refresh),
                    onPressed: _refresh,
                  ),
                ],
              ),
            ),
            // Buscador
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                decoration: const InputDecoration(
                  hintText: 'Buscar',
                  prefixIcon: Icon(Icons.search),
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onChanged: (v) => setState(() => _q = v),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final (value, label) in const [
                  (null, 'Todos'),
                  (false, 'Registrados'),
                  (true, 'Sin registrar'),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: _guests == value,
                    onSelected: (_) => setState(() => _guests = value),
                  ),
              ],
            ),
            const SizedBox(height: 4),

            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : filtered.isEmpty
                  ? const Center(child: Text('Sin usuarios'))
                  : ListView.builder(
                      controller: controller,
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      itemCount: filtered.length,
                      itemBuilder: (_, i) {
                        final u = filtered[i];
                        if (u.isGuest) return _guestCard(u);
                        final isEditing = _editingUserId == u.id;
final rawStatus = (u.subscriptionStatus ?? '');
final showStatus =
    rawStatus.isNotEmpty && rawStatus.toLowerCase() != 'none';
final showExpires =
    (u.subscriptionExpiresAt ?? '').isNotEmpty;

                        final hasActivePro = _hasActivePro(u);
                        return Card(
                          margin: const EdgeInsets.symmetric(vertical: 6),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: ListTile(
                              isThreeLine: true,
                              onTap: widget.onLoadDetail == null
                                  ? null
                                  : () => _openDetail(u),
                              contentPadding: const EdgeInsets.only(right: 4),
                              leading: const Icon(Icons.person),
                              title: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      u.name,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  if (u.wins > 0) ...[
                                    const SizedBox(width: 6),
                                    WinStarsBadge(
                                      wins: u.wins,
                                      size: 14,
                                      onTap: () => showWinStarsDetails(
                                        context,
                                        u.wins,
                                        userName: u.name,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const SizedBox(height: 4),
                                  Text('📞 ${u.phone}'),
                                  const SizedBox(height: 2),

                                  // Rol (edición / lectura)
                                  if (isEditing)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 6),
                                      child: Wrap(
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        spacing: 8,
                                        runSpacing: 6,
                                        children: [
                                          const Text(
                                            'Rol:',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          DropdownButton<int>(
                                            isDense: true,
                                            underline: const SizedBox.shrink(),
                                            hint: const Text(
                                              'Selecciona un rol',
                                            ),
                                            value:
                                                widget.roles.any(
                                                  (r) => r.id == _tempRoleId,
                                                )
                                                ? _tempRoleId
                                                : null,
                                            items: widget.roles
                                                .map(
                                                  (r) => DropdownMenuItem<int>(
                                                    value: r.id,
                                                    child: Text(r.name),
                                                  ),
                                                )
                                                .toList(),
                                            onChanged: _saving
                                                ? null
                                                : (val) => setState(
                                                    () => _tempRoleId = val,
                                                  ),
                                          ),
                                        ],
                                      ),
                                    )
                                  else
                                    Text(
                                      'Rol: ${(widget.roles.firstWhere(
                                        (r) => r.id == u.roleId,
                                        orElse: () => RoleItem(id: u.roleId, name: u.role.isEmpty ? 'Usuario' : u.role),
                                      ).name)}',
                                    ),

                                  const SizedBox(height: 2),
                                  Text('Suscripción: ${_subLabel(u)}'),
                                  if (showStatus) Text('Estado: ${_statusLabelEs(u)}'),
                                  if (showExpires)
                                    Text(
                                      'Vence: ${_fmtDate(u.subscriptionExpiresAt, expiry: true)}',
                                    ),
                                  if ((u.referredByName ?? '').isNotEmpty)
                                    Text(
                                      'Referido por: ${u.referredByName} (${u.referredByCode ?? ''})',
                                    ),

                                  const SizedBox(height: 2),
                                  Text('Código: ${u.code}'),
                                ],
                              ),

trailing: FittedBox(
  fit: BoxFit.scaleDown,
  child: isEditing
      ? Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Cancelar',
              icon: const Icon(Icons.close),
              color: Colors.red[700],
              onPressed: _saving ? null : _cancelEdit,
            ),
            IconButton(
              tooltip: 'Guardar',
              icon: const Icon(Icons.check),
              color: const Color(0xFFD4AF37),
              onPressed:
                  _saving || _tempRoleId == u.roleId ? null : () => _saveEdit(u),
            ),
          ],
        )
      : Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // ⭐ Botón PRO, solo si NO tiene PRO activa
            if (!hasActivePro)
              IconButton(
                tooltip: 'Activar PRO 30 días',
                icon: const Icon(Icons.star),
                color: Colors.amber[700],
                onPressed: widget.onManualGrantPro == null
                    ? null
                    : () => _grantPro(u),
              ),

            IconButton(
              tooltip: 'Editar rol',
              icon: const Icon(Icons.edit),
              color: const Color(0xFFD4AF37),
              onPressed: () => _startEdit(u),
            ),
            IconButton(
              tooltip: 'Eliminar usuario',
              icon: (_deletingId == u.id)
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.delete),
              color: Colors.red,
              onPressed:
                  (_deletingId == u.id) ? null : () => _confirmDelete(u),
            ),
          ],
        ),
),


                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class UserRow {
  final int id;
  final String name;
  final String phone;
  final String code;
  final int roleId;
  final String role;

  // 👇 nuevos (todos opcionales, vienen directo del backend)
  final String? subscription; // etiqueta que envía el backend (PRO/FREE o null)
  final String? subscriptionStatus; // p.ej. ACTIVE/CANCELED/GRACE…
  final String? subscriptionEntitlement; // p.ej. "pro"
  final String? subscriptionExpiresAt; // ISO string si viene
  final String? subscriptionProductId; // p.ej. "cmu_suscripcion"
  final String? referredByName; // quién lo refirió (si alguien)
  final String? referredByCode;

  /// Victorias acumuladas (estrellas de ganador).
  final int wins;

  /// Cliente sin cuenta al que el administrador le reserva números.
  final bool isGuest;
  final String note;

  /// Cuenta que ese cliente creó con el mismo teléfono, si la hay.
  final int? matchUserId;
  final String? matchUserName;

  const UserRow({
    required this.id,
    required this.name,
    required this.phone,
    required this.code,
    required this.roleId,
    required this.role,
    this.subscription,
    this.subscriptionStatus,
    this.subscriptionEntitlement,
    this.subscriptionExpiresAt,
    this.subscriptionProductId,
    this.referredByName,
    this.referredByCode,
    this.wins = 0,
    this.isGuest = false,
    this.note = '',
    this.matchUserId,
    this.matchUserName,
  });

  factory UserRow.fromJson(Map<String, dynamic> j) {
    return UserRow(
      id: (j['id'] as num).toInt(),
      name: (j['name'] ?? '') as String,
      phone: (j['phone'] ?? '') as String,
      code: (j['public_code'] ?? j['code'] ?? '') as String,
      roleId: (j['role_id'] as num?)?.toInt() ?? 2,
      role: (j['role'] ?? 'Usuario') as String,

      // 👇 vienen directo del backend Python
      subscription: j['subscription'] as String?,
      subscriptionStatus: j['subscription_status'] as String?,
      subscriptionEntitlement: (j['subscription_entitlement'] as String?)
          ?.toLowerCase(),
      subscriptionExpiresAt: j['subscription_expires_at'] as String?,
      subscriptionProductId: j['subscription_product_id'] as String?,
      referredByName: j['referred_by_name'] as String?,
      referredByCode: j['referred_by_code'] as String?,
      wins: (j['wins'] as num?)?.toInt() ?? 0,
      isGuest: j['is_guest'] == true,
      note: (j['admin_note'] ?? '') as String,
      matchUserId: (j['match_user_id'] as num?)?.toInt(),
      matchUserName: j['match_user_name'] as String?,
    );
  }

  UserRow copyWith({
    int? id,
    String? name,
    String? phone,
    String? code,
    int? roleId,
    String? role,
    String? subscription,
    String? subscriptionStatus,
    String? subscriptionEntitlement,
    String? subscriptionExpiresAt,
    String? subscriptionProductId,
    String? referredByName,
    String? referredByCode,
  }) {
    return UserRow(
      id: id ?? this.id,
      name: name ?? this.name,
      phone: phone ?? this.phone,
      code: code ?? this.code,
      roleId: roleId ?? this.roleId,
      role: role ?? this.role,
      subscription: subscription ?? this.subscription,
      subscriptionStatus: subscriptionStatus ?? this.subscriptionStatus,
      subscriptionEntitlement:
          subscriptionEntitlement ?? this.subscriptionEntitlement,
      subscriptionExpiresAt:
          subscriptionExpiresAt ?? this.subscriptionExpiresAt,
      subscriptionProductId:
          subscriptionProductId ?? this.subscriptionProductId,
      referredByName: referredByName ?? this.referredByName,
      referredByCode: referredByCode ?? this.referredByCode,
      wins: wins,
    );
  }
}

class RoleItem {
  final int id;
  final String name;
  const RoleItem({required this.id, required this.name});
}
