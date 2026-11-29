/// The palm study's session bundle: what one session sends, before it is
/// sealed to the study key. `ziro/ml/ziro_ml/study.py` opens and unpacks it
/// into the folders described in `ziro/ml/docs/capture_format.md`.
///
/// The bundle never names the person. It carries the random participant id,
/// the phone model, the lighting and (if the person chose to say) their skin
/// tone, which is only used to check the models work equally well for
/// everyone.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:ziro_vision/ziro_vision.dart';

const kStudyBundleFormat = 'zend-ziro-study-v1';

/// HPKE adds a 32-byte `enc` in front and a 16-byte tag at the end.
int studySealedSize(int plaintextLength) => 32 + plaintextLength + 16;

const kStudyLighting = {
  'dark': 'A dim room',
  'office': 'Indoors with the lights on',
  'window': 'Near a window',
  'sun': 'Outside in daylight',
};

/// Fitzpatrick types, in plain words. Optional.
const kStudySkinTones = {
  'I': 'Very light, always burns in the sun',
  'II': 'Light, usually burns',
  'III': 'Light brown, sometimes burns',
  'IV': 'Brown, rarely burns',
  'V': 'Dark brown, very rarely burns',
  'VI': 'Deeply dark brown to black, never burns',
};

/// One colour-flash clip, captured in pay mode with locally chosen colours.
class StudyFlashClip {
  const StudyFlashClip({required this.payload, required this.colours, required this.colourMs});
  final FlashPayload payload;
  final List<String> colours;
  final int colourMs;

  Map<String, Object?> toJson() => {
        ...payload.toJson(),
        'colours': colours,
        'colour_ms': colourMs,
        // Every study clip is a real palm. Attack samples come from staff sessions.
        'label': 'bona_fide',
      };
}

Uint8List buildStudyBundle({
  required String participantId,
  required String consentVersion,
  required bool allowFace,
  required bool allowFlash,
  required DateTime capturedAt,
  required String platform,
  required String device,
  required String lighting,
  required String? skinTone,
  required String modelVersion,
  required CaptureSamples samples,
  StudyFlashClip? flash,
}) {
  if (!kStudyLighting.containsKey(lighting)) throw ArgumentError.value(lighting, 'lighting');
  if (skinTone != null && !kStudySkinTones.containsKey(skinTone)) throw ArgumentError.value(skinTone, 'skinTone');
  if (samples.palms.isEmpty) throw ArgumentError('no palm images');
  final d = capturedAt.toUtc();
  final date = '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  final body = <String, Object?>{
    'format': kStudyBundleFormat,
    'participant_id': participantId,
    'consent_version': consentVersion,
    'choices': {'face': allowFace, 'flash': allowFlash},
    'date': date,
    'platform': platform,
    'device': device,
    'lighting': lighting,
    'fitzpatrick': skinTone,
    'model_version': modelVersion,
    'palms': {for (final e in samples.palms.entries) e.key.name: e.value},
    // Only what the person agreed to is ever put in.
    'face': allowFace ? samples.face : const <String>[],
    'flash': allowFlash && flash != null ? flash.toJson() : null,
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(body)));
}
