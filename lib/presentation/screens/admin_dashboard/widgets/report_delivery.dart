// Entrega un reporte ya descargado: en la web lo baja el navegador; en el
// celular se guarda y se ofrece abrirlo o compartirlo.
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'package:base_app/core/ui/dialogs.dart';
import 'package:base_app/core/utils/download/browser_download.dart';

import 'games_report.dart';

enum _ReportAction { close, open, share }

Future<void> deliverReport(BuildContext context, ReportFile report) async {
  if (kIsWeb) {
    downloadBytesInBrowser(
      report.bytes,
      fileName: report.name,
      mimeType: report.mimeType,
    );
    return;
  }

  final messenger = ScaffoldMessenger.of(context);
  void notify(String text) =>
      messenger.showAppSnackBar(SnackBar(content: Text(text)));

  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}/${report.name}');
  await file.writeAsBytes(report.bytes, flush: true);
  if (!context.mounted) return;

  final action = await showDialog<_ReportAction>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Reporte listo'),
      content: Text('${report.name}\n\n¿Qué deseas hacer?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(_ReportAction.close),
          child: const Text('Cerrar'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(_ReportAction.share),
          child: const Text('Compartir / Guardar'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(_ReportAction.open),
          child: const Text('Abrir'),
        ),
      ],
    ),
  );

  if (action == _ReportAction.open) {
    final result = await OpenFilex.open(file.path);
    if (result.type != ResultType.done) {
      notify('No se pudo abrir. Usa "Compartir / Guardar".');
    }
  } else if (action == _ReportAction.share) {
    await Share.shareXFiles([XFile(file.path)], text: 'Reporte de juegos');
  }
}
