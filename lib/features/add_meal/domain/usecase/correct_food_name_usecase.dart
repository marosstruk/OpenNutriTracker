import 'dart:math' as math;

import 'package:logging/logging.dart';
import 'package:opennutritracker/core/utils/ai_credential_storage.dart';
import 'package:opennutritracker/core/utils/food_name_validator.dart';
import 'package:opennutritracker/features/add_meal/domain/on_device_meal_reader.dart';

/// A second spelling to search for when a food name found nothing.
///
/// The food search has no tolerance for typos: `chicken snitzchel` finds
/// nothing on Open Food Facts, `chicken schnitzel` finds two hundred. The
/// device's model can usually tell what was meant, so it is asked — under
/// the same gates as every other on-device question ([mayAskOnDevice]), and
/// only after the search came back empty, because it also "corrects" words
/// that were right.
class CorrectFoodNameUseCase {
  static final _log = Logger('CorrectFoodNameUseCase');

  final AiCredentialStorage _credentials;
  final OnDeviceMealReader? _onDevice;

  CorrectFoodNameUseCase(this._credentials, {OnDeviceMealReader? onDevice})
    : _onDevice = onDevice;

  /// [name] respelt, or null to keep searching for [name] as it is.
  ///
  /// Null whenever the model cannot be asked, fails, or answers with
  /// something that is not a respelling of [name]. Every one of those is
  /// silent: the row already says nothing matched.
  Future<String?> correct(String name, {String? localeCode}) async {
    final original = name.trim();
    if (original.isEmpty) return null;
    if (!await mayAskOnDevice(
      _onDevice,
      _credentials,
      localeCode: localeCode,
    )) {
      return null;
    }

    final String answer;
    try {
      answer = (await _onDevice!.correctFoodName(
        original,
        localeCode: localeCode,
      )).trim();
    } on MealInterpreterException catch (e) {
      _log.info('No respelling from the device: ${e.reason}');
      return null;
    } catch (e, stackTrace) {
      _log.severe('Respelling failed unexpectedly', e, stackTrace);
      return null;
    }

    if (!FoodNameValidator.isValid(answer)) return null;
    if (answer.toLowerCase() == original.toLowerCase()) return null;
    if (!isRespelling(original, answer)) return null;
    return answer;
  }

  /// True when [to] is within one edit per three characters of [from],
  /// ignoring case: `chicken snitzchel` → `chicken schnitzel` is four in
  /// seventeen. Far enough for the typos measured, too near to swap one food
  /// for another — `tofu` → `tuna` is three in four, `kale` → `cake` two.
  static bool isRespelling(String from, String to) {
    final a = from.toLowerCase();
    final b = to.toLowerCase();
    return _editDistance(a, b) <= math.max(1, a.length ~/ 3);
  }

  /// Optimal string alignment distance: insertions, deletions,
  /// substitutions, and swapping two neighbouring letters, each costing one.
  static int _editDistance(String a, String b) {
    final rows = List.generate(
      a.length + 1,
      (i) => List<int>.filled(b.length + 1, 0)..[0] = i,
    );
    for (var j = 0; j <= b.length; j++) {
      rows[0][j] = j;
    }
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        var best = math.min(
          math.min(rows[i - 1][j] + 1, rows[i][j - 1] + 1),
          rows[i - 1][j - 1] + cost,
        );
        if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
          best = math.min(best, rows[i - 2][j - 2] + 1);
        }
        rows[i][j] = best;
      }
    }
    return rows[a.length][b.length];
  }
}
