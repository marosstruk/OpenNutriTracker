import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:opennutritracker/features/add_meal/domain/meal_items_api.dart';
import 'package:opennutritracker/features/add_meal/domain/on_device_meal_reader.dart';
import 'package:opennutritracker/features/add_meal/util/meal_text_parser.dart';

/// [OnDeviceMealReader] over a platform channel. On iOS 26 and later the
/// other end is Apple's on-device `SystemLanguageModel`
/// (`ios/Runner/OnDeviceModelChannel.swift`); nowhere else registers one, so
/// everywhere else answers [OnDeviceModelAvailability.unavailable].
///
/// **The same gates as every hosted provider**, applied here in Dart rather
/// than trusted to the platform: the model is handed [mealItemsToolSchema],
/// which has no nutrition fields, with only a list of the food names it sees
/// in front ([generationSchema]). Whatever comes back goes through
/// [mealItemsFromJson] and [validateParsedMealItems] — the latter checked
/// against the line the user typed, not the prompt built around it, so a
/// unit that only appears in the parser's draft is not mistaken for one the
/// user stated.
///
/// Logs carry a reason code and never the line or the reply.
class PlatformOnDeviceMealReader implements OnDeviceMealReader {
  static final _log = Logger('PlatformOnDeviceMealReader');

  static const defaultChannel = MethodChannel(
    'com.opennutritracker/on_device_model',
  );

  /// The native side cancels at this point and reports a timeout.
  static const defaultTimeout = Duration(seconds: 20);

  /// How much longer Dart waits than the native side does, so the native
  /// timeout normally wins and this one only catches a side that never
  /// answers at all.
  static const _timeoutGrace = Duration(seconds: 2);

  final MethodChannel _channel;
  final Duration timeout;

  PlatformOnDeviceMealReader({
    MethodChannel channel = defaultChannel,
    this.timeout = defaultTimeout,
  }) : _channel = channel;

  /// What the model is told before it sees the line.
  ///
  /// Deliberately not the hosted models' prompt. Given those longer rules,
  /// the on-device model filled in every optional field — a unit and an
  /// amount on every row, `1 g` of apple — and dropped foods. Short rules
  /// with worked examples stopped the guessed units and most of the dropped
  /// foods. It still puts a count of 1 on many rows that stated none, which
  /// the review row reads as one serving. The examples share no line with
  /// the cases it was measured on. One rule to a line: wrapping them changed
  /// what it dropped. The schema and the Dart-side checks are still the
  /// hosted ones.
  static const instructions =
      'You turn a meal description into the list of foods in it, so each can '
      'be looked up in a food database. You never estimate nutrition and '
      'never invent an amount.\n'
      '\n'
      'A simple rule-based parser already tried, and its draft is shown '
      'first. The draft is often wrong: it misses words such as "and", "und", '
      '"with", "mit" and commas, and amounts written as words. Treat the '
      'user\'s description as the truth and the draft only as a hint.\n'
      '\n'
      'Rules:\n'
      '- One item per food or drink the user names. Never drop a food the '
      'user names. Keep a named dish whole.\n'
      '- "query": the food name only, in the user\'s language, with no amount '
      'or measure in it.\n'
      '- "quantity": only a number the user wrote, as a number ("two" -> 2, '
      '"a", "an" or "ein" -> 1). If the user wrote no amount, leave it out.\n'
      '- "unit": only when the user wrote exactly that unit next to the '
      'number. A count such as "2 eggs" has NO unit. DO NOT guess a unit.\n'
      '- "portion": a household measure the user wrote (slice, cup, glass, '
      'tablespoon, teaspoon, piece, small, medium, large), translated to one '
      'English word even when the description is in another language '
      '("Scheiben" -> "slice", "Glas" -> "glass"). Leave it out if the user '
      'wrote none.\n'
      '- Leave out anything that is not food or drink: objects, activities, '
      'feelings. If nothing is food or drink, return an empty list.\n'
      '\n'
      'First write "foods": every food or drink the user names, in order. '
      'Then give one item for each of them.\n'
      '\n'
      'Examples (description -> items):\n'
      '"two apples and a cup of tea" -> [{"query":"apples","quantity":2},'
      '{"query":"tea","quantity":1,"portion":"cup"}]\n'
      '"2 Scheiben Käse mit Gurke" -> '
      '[{"query":"Käse","quantity":2,"portion":"slice"},{"query":"Gurke"}]\n'
      '"150 g rice, 0.5 l orange juice" -> '
      '[{"query":"rice","quantity":150,"unit":"g"},'
      '{"query":"orange juice","quantity":0.5,"unit":"l"}]\n'
      '"beef lasagna" -> [{"query":"beef lasagna"}]\n'
      '"ein Glas Wasser und ein Brötchen" -> '
      '[{"query":"Wasser","quantity":1,"portion":"glass"},'
      '{"query":"Brötchen","quantity":1}]\n'
      '"a pen and a coffee" -> [{"query":"coffee","quantity":1}]\n'
      '"called my mum" -> []\n'
      '"went swimming" -> []';

  /// [mealItemsToolSchema] with a `foods` list ahead of `items`.
  ///
  /// The model writes properties in order, and naming every food before
  /// describing any is what stopped it dropping the last food of a long line.
  /// Only `items` is read back.
  @visibleForTesting
  static Map<String, Object?> get generationSchema => channelSchema({
    ...mealItemsToolSchema,
    'properties': {
      'foods': {
        'type': 'array',
        'description':
            'Every food or drink the user names, in the order written, '
            'before the items are filled in. Nothing that is not food or '
            'drink.',
        'items': {'type': 'string'},
      },
      ...?mealItemsToolSchema['properties'] as Map<String, Object?>?,
    },
    'required': ['foods', ...?mealItemsToolSchema['required'] as List?],
  });

  /// The draft and the line, as the model sees them.
  ///
  /// The line goes last and is labelled as the user's, so an instruction
  /// typed into it reads as part of a meal rather than as part of the task.
  @visibleForTesting
  static String promptFor(String input, MealTextParseResult draft) {
    final draftItems = [
      for (final item in draft.items)
        {
          'query': item.query,
          if (item.quantity != null) 'quantity': item.quantity,
          if (item.unit != null) 'unit': item.unit,
          if (item.portion != null) 'portion': item.portion,
        },
    ];
    return 'Parser draft:\n${jsonEncode({'items': draftItems})}\n\n'
        'Meal description written by the user:\n$input';
  }

  /// What the model is told when asked to respell one food name.
  ///
  /// A question of its own rather than a rule in [instructions]: added
  /// there, it corrected none of seven misspelt lines and put amounts back
  /// into names. Asked on its own it fixed `chicken snitzchel` and
  /// `spagetti bolognaise`, and left brands alone — but it also respelt
  /// `Brötchen` as `Brätchen`, which is why it is only asked about a name
  /// the search found nothing for.
  static const correctionInstructions =
      'You correct the spelling of a food name that someone typed into a '
      'food diary, so it can be found in a food database.\n'
      'Rules:\n'
      '- Fix spelling mistakes and wrong apostrophes. Keep the same language '
      'and the same food: never translate it and never swap it for a '
      'different food.\n'
      '- Keep brand names exactly as written.\n'
      '- If the name is already spelled correctly, or you are not sure, '
      'return it unchanged.';

  /// Shorter than [timeout]: a respelling took about half a second, and the
  /// row is already showing that nothing matched.
  static const correctionTimeout = Duration(seconds: 8);

  @visibleForTesting
  static Map<String, Object?> get correctionSchema => channelSchema({
    'type': 'object',
    'properties': {
      'name': {
        'type': 'string',
        'description': 'The food name, spelled correctly.',
      },
    },
    'required': ['name'],
  });

  @override
  Future<OnDeviceModelAvailability> availability({String? localeCode}) async {
    try {
      final answer = await _channel.invokeMethod<String>('availability', {
        'localeCode': localeCode,
      });
      return OnDeviceModelAvailability.values.asNameMap()[answer] ??
          OnDeviceModelAvailability.unavailable;
    } on MissingPluginException {
      // No native side: Android, a widget test, or a build without it.
      return OnDeviceModelAvailability.unavailable;
    } on PlatformException catch (e) {
      _log.info('Availability check failed: ${e.code}');
      return OnDeviceModelAvailability.unavailable;
    }
  }

  @override
  Future<void> prewarm() async {
    try {
      await _channel.invokeMethod<void>('prewarm');
    } on MissingPluginException {
      // Nothing to warm.
    } on PlatformException catch (e) {
      _log.info('Prewarm failed: ${e.code}');
    }
  }

  @override
  Future<MealTextParseResult> review(
    String input,
    MealTextParseResult draft, {
    String? localeCode,
  }) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) {
      return const MealTextParseResult(items: [], errors: []);
    }

    final decoded = await _generate(
      instructions: localeCode == null
          ? instructions
          : '$instructions\nThe user\'s app language is "$localeCode".',
      prompt: promptFor(trimmed, draft),
      schema: generationSchema,
      timeout: timeout,
    );

    return _withoutUnstatedOnes(
      validateParsedMealItems(
        mealItemsFromJson(decoded['items']),
        statedIn: trimmed,
      ),
      trimmed,
    );
  }

  /// [result] without a count of 1 that nothing in [line] supports.
  ///
  /// Measured on 78 lines, the model put a count on 32 of the 42 foods whose
  /// line gave no amount, every one of them 1, and a bare count takes the
  /// food's own portion: `mashed potato’s` became one 450 g pack, shown as
  /// settled. Without the count the row falls back to the food's serving, or
  /// to a default it marks as not stated, as it does for the parser.
  ///
  /// A 1 stays when the line writes a `1` for that food — the number on its
  /// own, not inside `0.1`, followed by the food's whole name, which may
  /// start a word later (`1 large egg`), with no comma or other number
  /// between — or with a household measure the instructions name, which a
  /// model reports only when there is one to report. One `1` used to vouch
  /// for every row, so in `1 egg with mashed potatoes` the potatoes kept a
  /// count nobody gave them, and a first-word prefix let `1 chicken breast`
  /// vouch for `chicken soup` and `1 apple` for `applesauce`.
  ///
  /// It goes for `a banana` too, whose `a` cannot be told from no amount at
  /// all without a word list per language; that row lands on the banana's
  /// own serving, which is one banana. Counts above 1 were never invented,
  /// and stay.
  static MealTextParseResult _withoutUnstatedOnes(
    MealTextParseResult result,
    String line,
  ) {
    final tokens = [
      for (final match in _token.allMatches(line.toLowerCase()))
        match.group(0)!,
    ];
    return MealTextParseResult(
      items: [
        for (final item in result.items)
          item.quantity == 1 &&
                  item.unit == null &&
                  !_householdMeasures.contains(item.portion?.toLowerCase()) &&
                  !_writesOneFor(tokens, item.query)
              ? ParsedMealItem(query: item.query, portion: item.portion)
              : item,
      ],
      errors: result.errors,
    );
  }

  /// True when [tokens] hold a `1` followed by every word of [food], in
  /// order, starting at the next word or the one after, and with no
  /// separator or other number before it.
  static bool _writesOneFor(List<String> tokens, String food) {
    final name = [
      for (final match in _token.allMatches(food.toLowerCase()))
        if (_letterRun.hasMatch(match.group(0)!)) match.group(0)!,
    ];
    if (name.isEmpty) return false;
    for (var i = 0; i < tokens.length; i++) {
      if (tokens[i] != '1') continue;
      for (var start = i + 1; start <= i + 2; start++) {
        if (_namesAt(tokens, start, name)) return true;
        if (start >= tokens.length || !_letterRun.hasMatch(tokens[start])) {
          break;
        }
      }
    }
    return false;
  }

  /// True when [tokens] from [start] on are the words of [name].
  static bool _namesAt(List<String> tokens, int start, List<String> name) {
    if (start + name.length > tokens.length) return false;
    for (var k = 0; k < name.length; k++) {
      if (!_sameWord(tokens[start + k], name[k])) return false;
    }
    return true;
  }

  /// The same word, or one is the other's English plural: `egg` and `eggs`,
  /// `peach` and `peaches`, `berry` and `berries`. Never a longer word, so
  /// `apple` is not `applesauce`; in other languages the words must match
  /// as written, and a miss only costs the count.
  static bool _sameWord(String a, String b) =>
      a == b || _isPluralOf(a, b) || _isPluralOf(b, a);

  static bool _isPluralOf(String plural, String word) =>
      plural == '${word}s' ||
      plural == '${word}es' ||
      (word.endsWith('y') &&
          plural == '${word.substring(0, word.length - 1)}ies');

  /// The measures [instructions] lists, their short forms, and the
  /// containers a meal is counted in. `piece` and `serving` are left out: the
  /// model puts them on foods nobody counted.
  static const _householdMeasures = {
    'slice',
    'cup',
    'glass',
    'tablespoon',
    'tbsp',
    'teaspoon',
    'tsp',
    'bowl',
    'can',
    'bottle',
    'handful',
    'small',
    'medium',
    'large',
  };

  /// A whole number (`0.1` and `1,5` are one token each, never a `1`), a run
  /// of letters, or a separator, which ends the words a number can count.
  /// `1x` reads as `1` and `x`.
  static final _token = RegExp(
    r'\d+(?:[.,]\d+)?|\p{L}+|[,;+\n、，；]',
    unicode: true,
  );

  static final _letterRun = RegExp(r'^\p{L}+', unicode: true);

  @override
  Future<String> correctFoodName(String name) async {
    final decoded = await _generate(
      instructions: correctionInstructions,
      prompt: 'Food name:\n${name.trim()}',
      schema: correctionSchema,
      timeout: correctionTimeout,
    );
    final corrected = decoded['name'];
    if (corrected is! String) {
      throw const MealInterpreterException('on-device reply has no name');
    }
    return corrected;
  }

  /// One generation over the channel, decoded to the object the schema
  /// asked for. Every way that can fail is a [MealInterpreterException].
  Future<Map<Object?, Object?>> _generate({
    required String instructions,
    required String prompt,
    required Map<String, Object?> schema,
    required Duration timeout,
  }) async {
    final String? reply;
    try {
      reply = await _channel
          .invokeMethod<String>('generate', {
            'instructions': instructions,
            'prompt': prompt,
            'schema': schema,
            'timeoutMs': timeout.inMilliseconds,
          })
          .timeout(timeout + _timeoutGrace);
    } on MissingPluginException {
      throw const MealInterpreterException(
        'no on-device model',
        failure: MealInterpreterFailure.unsupported,
      );
    } on PlatformException catch (e) {
      // The code only: the native side never puts the prompt in a message,
      // and this stays true if it ever starts to.
      _log.info('On-device generation failed: ${e.code}');
      throw MealInterpreterException(
        'on-device generation failed: ${e.code}',
        failure: _failureFor(e.code),
      );
    } on TimeoutException {
      throw const MealInterpreterException('on-device model did not answer');
    }

    if (reply == null) {
      throw const MealInterpreterException('on-device model returned nothing');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(reply);
    } catch (_) {
      throw const MealInterpreterException('malformed on-device reply');
    }
    if (decoded is! Map) {
      throw const MealInterpreterException('on-device reply is not an object');
    }
    return decoded;
  }

  /// Codes come from `OnDeviceModelChannel.swift`. Every one of them ends in
  /// the parser's rows in silence, so nothing reads the category today; it
  /// is set as a hosted client would set it, so the exception means the same
  /// wherever it came from. A timeout stays [MealInterpreterFailure.transient]
  /// for that reason: the hosted APIs on the same 20-second budget report it
  /// that way.
  static MealInterpreterFailure _failureFor(String code) => switch (code) {
    'guardrail' || 'refusal' => MealInterpreterFailure.rejected,
    'unavailable' ||
    'unsupportedLocale' ||
    'unsupportedSchema' ||
    'assetsUnavailable' => MealInterpreterFailure.unsupported,
    _ => MealInterpreterFailure.transient,
  };

  /// [schema] in the form the native side builds a generation schema from.
  ///
  /// JSON Schema keeps properties in an object, and an object loses its order
  /// on the way through the platform channel. The order is the order the
  /// model writes the fields in, so it is made a list here: `query` first,
  /// then the amount, then the portion that qualifies it. A field added to
  /// the schema later is still sent, after these.
  ///
  /// Throws [ArgumentError] for a construct the native side cannot express;
  /// the test over [mealItemsToolSchema] is what keeps that from shipping.
  @visibleForTesting
  static Map<String, Object?> channelSchema(Map<String, Object?> schema) {
    final type = schema['type'];
    final description = schema['description'];
    final base = <String, Object?>{
      'type': type,
      if (description is String) 'description': description,
    };
    switch (type) {
      case 'object':
        final properties =
            (schema['properties'] as Map?)?.cast<String, Object?>() ?? {};
        final required = {...?(schema['required'] as List?)?.cast<String>()};
        final declared = properties.keys.toList();
        final names = [...declared]
          ..sort((a, b) {
            final byOrder = _orderOf(a).compareTo(_orderOf(b));
            return byOrder != 0
                ? byOrder
                : declared.indexOf(a).compareTo(declared.indexOf(b));
          });
        return {
          ...base,
          'properties': [
            for (final name in names)
              {
                'name': name,
                'required': required.contains(name),
                'schema': channelSchema(
                  (properties[name] as Map).cast<String, Object?>(),
                ),
              },
          ],
        };
      case 'array':
        return {
          ...base,
          'items': channelSchema(
            (schema['items'] as Map).cast<String, Object?>(),
          ),
        };
      case 'string':
        final choices = schema['enum'];
        return {
          ...base,
          if (choices is List) 'enum': choices.cast<String>().toList(),
        };
      case 'number' || 'integer' || 'boolean':
        return base;
      default:
        throw ArgumentError.value(type, 'type', 'not expressible on device');
    }
  }

  static const _propertyOrder = ['query', 'quantity', 'unit', 'portion'];

  static int _orderOf(String name) {
    final index = _propertyOrder.indexOf(name);
    return index == -1 ? _propertyOrder.length : index;
  }
}
