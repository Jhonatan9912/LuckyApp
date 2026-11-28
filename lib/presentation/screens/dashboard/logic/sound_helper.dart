import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:logging/logging.dart'; // ✅ nuevo

class SoundHelper {
  static final AudioPlayer _player = AudioPlayer();
  static final Logger _logger = Logger('SoundHelper'); // ✅ nuevo

  static Future<void> playPopSound() async {
    // No se espera al audio: en web y en algunos celulares la reproducción
    // puede quedar pendiente y bloquear la reserva.
    unawaited(
      _play()
          .timeout(const Duration(seconds: 2))
          .catchError((Object e) => _logger.warning('Sonido: $e')),
    );
  }

  static Future<void> _play() async {
    if (!kIsWeb) await _player.stop(); // Detiene la reproducción anterior
    await _player.play(AssetSource('sounds/pop.mp3'));
  }
}
