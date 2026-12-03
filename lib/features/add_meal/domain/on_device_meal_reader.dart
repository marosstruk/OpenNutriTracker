import 'package:opennutritracker/core/utils/ai_credential_storage.dart';
import 'package:opennutritracker/features/add_meal/util/meal_text_parser.dart';

export 'package:opennutritracker/features/add_meal/domain/meal_interpreter_exception.dart';

/// Whether the platform's own language model can read a meal line right now.
///
/// Mirrors the reasons Apple's `SystemLanguageModel.availability` gives, plus
/// the two this app adds: a language the model does not support, and
/// [unavailable] for everything else — no platform implementation at all
/// (Android, a widget test, iOS before 26), or an answer this build does not
/// recognise. Only [available] lets a line be sent.
enum OnDeviceModelAvailability {
  available,

  /// The hardware cannot run the model at all.
  deviceNotEligible,

  /// The hardware can, but the user has Apple Intelligence switched off, or
  /// it is not offered in their region or Siri language.
  appleIntelligenceNotEnabled,

  /// Still downloading, or held back by the system for now. Can change while
  /// the app is open, which is why availability is asked per read.
  modelNotReady,

  /// The model runs, but not in the app's language.
  unsupportedLocale,

  unavailable,
}

/// The model that ships with the device, asked to check the deterministic
/// parser's reading of a meal line.
///
/// **A reviewer, not a reader.** It is handed both the line and the draft
/// [parseMealText] produced, and returns corrected items — so a small model
/// starts from a reading that is usually right rather than from nothing.
///
/// Nothing it is given leaves the device, which is why it needs no key and
/// no agreement. It is still a model, so its answer is held to the same
/// rules as a hosted one: the shared schema with no nutrition fields, and
/// `validateParsedMealItems` on the way back.
abstract interface class OnDeviceMealReader {
  /// Asked before every read rather than cached: Apple Intelligence can be
  /// switched on, or finish downloading, while the app is open.
  Future<OnDeviceModelAvailability> availability({String? localeCode});

  /// Best effort: loads the model ahead of the first read so the review
  /// screen waits less. Never throws.
  Future<void> prewarm();

  /// Raises [MealInterpreterException] for every ordinary failure, so the
  /// caller can keep [draft] instead.
  Future<MealTextParseResult> review(
    String input,
    MealTextParseResult draft, {
    String? localeCode,
  });

  /// [name] as the model would spell it, for a food the search found
  /// nothing for. Often [name] unchanged. Raises [MealInterpreterException]
  /// for every ordinary failure.
  Future<String> correctFoodName(String name, {String? localeCode});
}

/// Whether [reader] may be asked about what the user typed right now.
///
/// Hidden AI features (#1518) switch it off too: hidden means nothing is
/// sent to a model, and a model on the device is still a model reading the
/// line. No key and no agreement are needed otherwise, because nothing
/// leaves the device.
Future<bool> mayAskOnDevice(
  OnDeviceMealReader? reader,
  AiCredentialStorage credentials, {
  String? localeCode,
}) async {
  if (reader == null) return false;
  if (await credentials.isHidden()) return false;
  return await reader.availability(localeCode: localeCode) ==
      OnDeviceModelAvailability.available;
}
