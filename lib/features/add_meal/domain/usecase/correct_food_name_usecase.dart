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
      answer = (await _onDevice!.correctFoodName(original)).trim();
    } on MealInterpreterException catch (e) {
      _log.info('No respelling from the device: ${e.reason}');
      return null;
    } catch (e, stackTrace) {
      _log.severe('Respelling failed unexpectedly', e, stackTrace);
      return null;
    }

    if (!FoodNameValidator.isValid(answer)) return null;
    if (answer.toLowerCase() == original.toLowerCase()) return null;
    if (!_isRespelling(original, answer)) return null;
    return answer;
  }

  /// True when [to] respells [from] word by word, ignoring case: the same
  /// number of words, each either unchanged, within one edit per three of
  /// its own letters, or — from six letters up — the same letters in another
  /// order, which is how `snitzchel` reaches `schnitzel`.
  ///
  /// Per word, because a bound over the whole name grows with the words that
  /// did not change: `fried tofu` → `fried tuna` passed as three edits in
  /// ten. Measured per word, `tofu` → `tuna` is three in four, and `kale` →
  /// `cake` two in four, and both are refused.
  static bool _isRespelling(String from, String to) {
    final a = from.toLowerCase().split(_space);
    final b = to.toLowerCase().split(_space);
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] == b[i]) continue;
      if (_editDistance(a[i], b[i]) <= math.max(1, a[i].length ~/ 3)) {
        continue;
      }
      if (a[i].length >= 6 && _sameLetters(a[i], b[i])) continue;
      return false;
    }
    return true;
  }

  static final _space = RegExp(r'\s+');

  static bool _sameLetters(String a, String b) {
    if (a.length != b.length) return false;
    return (a.split('')..sort()).join() == (b.split('')..sort()).join();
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
