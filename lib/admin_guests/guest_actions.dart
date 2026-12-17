// Acciones del administrador sobre un cliente sin registrar (web y app).
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/web/theme/web_theme.dart';

import 'guest_api.dart';
import 'guest_reserve_screen.dart';

/// Abre "Reservar para un cliente" con el mismo tema de la pantalla actual.
Future<void> openGuestReserve(
  BuildContext context, {
  String name = '',
  String phone = '',
  String note = '',
}) {
  // En web usa el tema oscuro del panel y ocupa todo el ancho
  final theme = kIsWeb ? buildWebTheme() : Theme.of(context);
  return Navigator.of(context).push(
    MaterialPageRoute(
      settings: const RouteSettings(name: '/admin/reservar'),
      builder: (_) => Theme(
        data: theme,
        child: GuestReserveScreen(name: name, phone: phone, note: note),
      ),
    ),
  );
}

/// Cambia nombre, teléfono y nota. Devuelve true si se guardó.
Future<bool> editGuest(
  BuildContext context, {
  required int id,
  required String name,
  required String phone,
  required String note,
  GuestApi? api,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _EditGuestDialog(
      id: id,
      name: name,
      phone: phone,
      note: note,
      api: api ?? GuestApi(),
    ),
  );
  return saved == true;
}

/// Pasa las reservas a la cuenta que la persona creó. Devuelve true si se hizo.
Future<bool> linkGuest(
  BuildContext context, {
  required int guestId,
  required String guestName,
  required int userId,
  required String userName,
  GuestApi? api,
}) async {
  final ok = await AppDialogs.confirmPlain(
    context: context,
    title: '¿Es la misma persona?',
    message:
        'Las reservas del cliente "$guestName" pasarán a la cuenta de '
        '"$userName" (mismo teléfono) y el cliente sin registrar desaparecerá. '
        'Confirma con la persona antes: no se puede deshacer.',
    okText: 'Sí, pasar reservas',
  );
  if (!ok) return false;
  try {
    await (api ?? GuestApi()).link(guestId, userId);
  } catch (e) {
    if (context.mounted) {
      await AppDialogs.error(
        context: context,
        title: 'No se pudo',
        message: '$e',
      );
    }
    return false;
  }
  return true;
}

class _EditGuestDialog extends StatefulWidget {
  final int id;
  final String name;
  final String phone;
  final String note;
  final GuestApi api;
  const _EditGuestDialog({
    required this.id,
    required this.name,
    required this.phone,
    required this.note,
    required this.api,
  });

  @override
  State<_EditGuestDialog> createState() => _EditGuestDialogState();
}

class _EditGuestDialogState extends State<_EditGuestDialog> {
  late final _name = TextEditingController(text: widget.name);
  late final _phone = TextEditingController(text: widget.phone);
  late final _note = TextEditingController(text: widget.note);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.update(widget.id, {
        'name': _name.text.trim(),
        'phone': _phone.text.trim(),
        'note': _note.text.trim(),
      });
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Datos del cliente'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 4),
              TextField(
                controller: _name,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(labelText: 'Nombre'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _phone,
                keyboardType: TextInputType.phone,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(labelText: 'Teléfono'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _note,
                minLines: 3,
                maxLines: 6,
                maxLength: 500,
                decoration: const InputDecoration(labelText: 'Nota'),
              ),
              if (_error != null)
                Text(
                  _error!,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: const Text('Guardar'),
        ),
      ],
    );
  }
}
