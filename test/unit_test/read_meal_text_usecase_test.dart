import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:opennutritracker/core/utils/ai_credential_storage.dart';
import 'package:opennutritracker/features/add_meal/domain/meal_text_interpreter.dart';
import 'package:opennutritracker/features/add_meal/domain/on_device_meal_reader.dart';
import 'package:opennutritracker/features/add_meal/domain/usecase/correct_food_name_usecase.dart';
import 'package:opennutritracker/features/add_meal/domain/usecase/read_meal_text_usecase.dart';
import 'package:opennutritracker/features/add_meal/util/meal_text_parser.dart';

class _MemoryStorage implements FlutterSecureStorage {
  /// Starts with the agreement already given.
  ///
  /// A stored credential is only usable once the user has agreed to what
  /// leaves the device (#836), so a store holding a key and no agreement is a
  /// state the app cannot reach. These tests arrange a working feature, which
  /// now means configured *and* agreed to.
  final store = <String, String>{'AiTermsAcceptedTag': 'true'};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => store[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => store.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Returns a canned reading, or throws. Records what it was asked.
class _FakeInterpreter implements MealTextInterpreter {
  final MealTextParseResult? result;
  final Object? throws;

  String? sawInput;
  String? sawLocale;
  var calls = 0;

  _FakeInterpreter({this.result, this.throws});

  @override
  Future<MealTextParseResult> interpret(
    String input, {
    String? localeCode,
  }) async {
    calls++;
    sawInput = input;
    sawLocale = localeCode;
    if (throws != null) throw throws!;
    return result!;
  }
}

void main() {
  late _MemoryStorage backing;
  late AiCredentialStorage credentials;

  setUp(() {
    backing = _MemoryStorage();
    credentials = AiCredentialStorage(backing);
  });

  ReadMealTextUseCase useCaseWith(_FakeInterpreter interpreter) =>
      ReadMealTextUseCase(credentials, (_) => interpreter);

  group('with no key configured', () {
    test('uses the parser and never builds an interpreter', () async {
      final interpreter = _FakeInterpreter(
        result: const MealTextParseResult(items: [], errors: []),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(reading.result.items.single.query, 'toast');
      expect(interpreter.calls, 0);
    });
  });

  group('with a key but the switch off', () {
    test('uses the parser', () async {
      await credentials.writeApiKey('sk-test');
      await credentials.setEnabled(false);
      final interpreter = _FakeInterpreter(
        result: const MealTextParseResult(items: [], errors: []),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(interpreter.calls, 0);
    });
  });

  group('with the feature on', () {
    setUp(() async => credentials.writeApiKey('sk-test'));

    test('uses the model and says so', () async {
      final interpreter = _FakeInterpreter(
        result: const MealTextParseResult(
          items: [ParsedMealItem(query: 'chicken caesar salad')],
          errors: [],
        ),
      );

      final reading = await useCaseWith(
        interpreter,
      ).read('I had a chicken caesar salad', localeCode: 'de');

      expect(reading.usedModel, isTrue);
      expect(reading.result.items.single.query, 'chicken caesar salad');
      expect(interpreter.sawInput, 'I had a chicken caesar salad');
      expect(interpreter.sawLocale, 'de');
    });

    test('falls back to the parser when the provider fails', () async {
      // The model is an improvement to a working feature, never a
      // dependency of it: no network must land the user exactly where tier 0
      // left them, with nothing to dismiss.
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException('request failed'),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(reading.result.items.single.query, 'toast');
      expect(reading.result.items.single.quantity, 100);
    });

    test('falls back when the key is rejected', () async {
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException(
          'unauthorized',
          failure: MealInterpreterFailure.auth,
          statusCode: 401,
        ),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(reading.result.items, hasLength(1));
      // ...and says why. On a Pixel 6 a mistyped key produced a plausible
      // screen of parser rows with no indication at all, discoverable only
      // in `adb logcat`, while every request still made the round trip.
      expect(reading.modelFailure, MealTextModelFailure.auth);
    });

    test('reports a model nothing can serve', () async {
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException(
          'no endpoints',
          failure: MealInterpreterFailure.unsupported,
          statusCode: 404,
        ),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.result.items, hasLength(1));
      expect(reading.modelFailure, MealTextModelFailure.unsupported);
    });

    test('reports a destination the app refused to send to', () async {
      // #758. The one failure in this list the *app* caused, which makes it
      // the most important to say out loud: silence would leave someone
      // whose server is at plain `http://` on the open internet with parser
      // rows forever and no hint that the configuration will never be
      // honoured.
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException(
          'plaintext to a public address',
          failure: MealInterpreterFailure.insecureDestination,
        ),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(reading.result.items, hasLength(1));
      expect(reading.modelFailure, MealTextModelFailure.insecureDestination);
    });

    test('reports a server that ran out of time', () async {
      // #774. This one is not silent, and the budget is why: only a server
      // the user runs classifies a timeout this way, and only after 120s —
      // six times what a hosted API gets. A cold model load finishes well
      // inside that; hardware that cannot serve the chosen model does not,
      // and will not tomorrow either.
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException(
          'request timed out',
          failure: MealInterpreterFailure.timeout,
        ),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      // The rows are still the parser's: saying why must not cost the entry.
      expect(reading.usedModel, isFalse);
      expect(reading.result.items, hasLength(1));
      expect(reading.modelFailure, MealTextModelFailure.timeout);
    });

    test('stays quiet about failures that may fix themselves', () async {
      // The notice is only worth anything if it is rare. A dropped
      // connection resolves on its own, and a banner that fires for those is
      // one people learn to scroll past — which would cost it the value it
      // has for a wrong key.
      for (final e in const [
        // Named for what it is now that a timeout has a meaning of its own:
        // this is the default, a socket failure with no status behind it.
        MealInterpreterException('connection closed'),
        MealInterpreterException(
          'rate limited',
          failure: MealInterpreterFailure.transient,
          statusCode: 429,
        ),
        MealInterpreterException(
          'server error',
          failure: MealInterpreterFailure.transient,
          statusCode: 503,
        ),
        MealInterpreterException(
          'bad request',
          failure: MealInterpreterFailure.rejected,
          statusCode: 400,
        ),
      ]) {
        final reading = await useCaseWith(
          _FakeInterpreter(throws: e),
        ).read('100g toast');

        expect(reading.result.items, hasLength(1), reason: '$e');
        expect(reading.modelFailure, isNull, reason: '$e');
      }
    });

    test('says nothing when the model answered', () async {
      final reading = await useCaseWith(
        _FakeInterpreter(
          result: const MealTextParseResult(items: [], errors: []),
        ),
      ).read('100g toast');

      expect(reading.usedModel, isTrue);
      expect(reading.modelFailure, isNull);
    });

    test(
      'falls back when the interpreter throws something unexpected',
      () async {
        // A bug in the interpreter must not cost the user their meal entry.
        final interpreter = _FakeInterpreter(throws: StateError('boom'));

        final reading = await useCaseWith(interpreter).read('100g toast');

        expect(reading.usedModel, isFalse);
        expect(reading.result.items.single.query, 'toast');
      },
    );

    test('an empty answer is trusted, not overridden by the parser', () async {
      // Found on a Pixel 6: "meine Steuererklärung und ein Tacker" made the
      // model correctly return nothing, and the old rule replaced that with
      // the parser — which turns any sentence into a query and produced a
      // cheese-roll match the user had to skip. An empty list is a judgment
      // the model was asked to make.
      final interpreter = _FakeInterpreter(
        result: const MealTextParseResult(items: [], errors: []),
      );

      final reading = await useCaseWith(
        interpreter,
      ).read('my tax return and a stapler');

      expect(reading.result.items, isEmpty);
      expect(reading.usedModel, isTrue);
    });

    test('a failure still falls back, unlike an empty answer', () async {
      // The distinction the old rule missed: a model that could not answer
      // is not a model that answered "nothing".
      final interpreter = _FakeInterpreter(
        throws: const MealInterpreterException('request failed'),
      );

      final reading = await useCaseWith(interpreter).read('100g toast');

      expect(reading.usedModel, isFalse);
      expect(reading.result.items.single.query, 'toast');
    });

    test('reads text the parser cannot segment at all', () async {
      // #623: a language with no spaces between words. The deterministic
      // parser cannot express a count here without per-locale word lists,
      // which #600 refused; a model needs none.
      final interpreter = _FakeInterpreter(
        result: const MealTextParseResult(
          items: [
            ParsedMealItem(query: '鸡蛋', quantity: 2),
            ParsedMealItem(query: '牛奶', quantity: 200, unit: 'ml'),
          ],
          errors: [],
        ),
      );

      final reading = await useCaseWith(
        interpreter,
      ).read('2个鸡蛋，200ml牛奶', localeCode: 'zh');

      expect(reading.usedModel, isTrue);
      expect(reading.result.items, hasLength(2));
      expect(reading.result.items[0].quantity, 2);
    });
  });

  group('with a model on the device', () {
    late _FakeOnDevice onDevice;

    ReadMealTextUseCase useCaseOnDevice(_FakeInterpreter interpreter) =>
        ReadMealTextUseCase(
          credentials,
          (_) => interpreter,
          onDevice: onDevice,
        );

    const reviewed = MealTextParseResult(
      items: [ParsedMealItem(query: 'toast', quantity: 100, unit: 'g')],
      errors: [],
    );

    late _FakeInterpreter unused;

    setUp(() {
      onDevice = _FakeOnDevice(result: reviewed);
      unused = _FakeInterpreter(
        result: const MealTextParseResult(items: [], errors: []),
      );
    });

    test('reviews the parser draft when nothing is configured', () async {
      final reading = await useCaseOnDevice(
        unused,
      ).read('100g toast', localeCode: 'de');

      expect(reading.reader, MealTextReader.onDeviceModel);
      expect(reading.result, same(reviewed));
      expect(reading.modelFailure, isNull);
      expect(onDevice.sawInput, '100g toast');
      expect(onDevice.sawDraft!.items.single.query, 'toast');
      expect(onDevice.sawDraft!.items.single.quantity, 100);
      expect(onDevice.sawLocale, 'de');
      expect(onDevice.sawAvailabilityLocale, 'de');
    });

    test('reads the line while the configured model is paused', () async {
      await credentials.writeApiKey('sk-test');
      await credentials.setEnabled(false);

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.onDeviceModel);
      expect(unused.calls, 0);
    });

    test('reads the line when the configured model fails, and still says '
        'why it failed', () async {
      await credentials.writeApiKey('sk-test');
      final failing = _FakeInterpreter(
        throws: const MealInterpreterException(
          'unauthorized',
          failure: MealInterpreterFailure.auth,
        ),
      );

      final reading = await useCaseOnDevice(failing).read('100g toast');

      expect(reading.reader, MealTextReader.onDeviceModel);
      expect(reading.result, same(reviewed));
      expect(reading.modelFailure, MealTextModelFailure.auth);
    });

    test('is not asked when the configured model answers', () async {
      await credentials.writeApiKey('sk-test');
      final answering = _FakeInterpreter(
        result: const MealTextParseResult(
          items: [ParsedMealItem(query: 'toast')],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(answering).read('100g toast');

      expect(reading.reader, MealTextReader.remoteModel);
      expect(onDevice.reviews, 0);
    });

    test('is not asked while Use Apple Intelligence is off', () async {
      await credentials.setOnDeviceEnabled(false);

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.parser);
      expect(onDevice.reviews, 0);
      expect(await useCaseOnDevice(unused).readsOnDevice(), isFalse);
    });

    test('still reads while the AI features are hidden', () async {
      // Its own switch decides, not Show AI Features (#1518), which hides
      // what talks to a provider; this model talks to none.
      await credentials.setOnDeviceEnabled(true);
      await credentials.setHidden(true);

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.onDeviceModel);
    });

    test('is not asked for someone who hid the AI features before it '
        'arrived', () async {
      await credentials.setHidden(true);

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.parser);
      expect(onDevice.reviews, 0);
    });

    test('is not asked when the device cannot run it', () async {
      onDevice.answer = OnDeviceModelAvailability.appleIntelligenceNotEnabled;

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.parser);
      expect(reading.result.items.single.query, 'toast');
      expect(onDevice.reviews, 0);
    });

    test('falls back to the parser in silence when it fails', () async {
      onDevice = _FakeOnDevice(
        throws: const MealInterpreterException(
          'guardrail',
          failure: MealInterpreterFailure.rejected,
        ),
      );

      final reading = await useCaseOnDevice(unused).read('100g toast');

      expect(reading.reader, MealTextReader.parser);
      expect(reading.result.items.single.quantity, 100);
      expect(reading.modelFailure, isNull);
    });

    test('keeps the configured model failure when both fail', () async {
      await credentials.writeApiKey('sk-test');
      onDevice = _FakeOnDevice(throws: StateError('a bug'));
      final failing = _FakeInterpreter(
        throws: const MealInterpreterException(
          'no credit',
          failure: MealInterpreterFailure.billing,
        ),
      );

      final reading = await useCaseOnDevice(failing).read('100g toast');

      expect(reading.reader, MealTextReader.parser);
      expect(reading.result.items.single.query, 'toast');
      expect(reading.modelFailure, MealTextModelFailure.billing);
    });

    test('an empty answer is trusted, as from any model', () async {
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(items: [], errors: []),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('meine Steuererklärung und ein Tacker');

      expect(reading.reader, MealTextReader.onDeviceModel);
      expect(reading.result.items, isEmpty);
    });

    test(
      'an amount the parser measured survives a review that lost it',
      () async {
        // As the model answered on a Mac: the litre became a portion word.
        onDevice = _FakeOnDevice(
          result: const MealTextParseResult(
            items: [
              ParsedMealItem(query: 'slices of pizza', quantity: 2),
              ParsedMealItem(query: 'water', quantity: 1, portion: 'liter'),
            ],
            errors: [],
          ),
        );

        final reading = await useCaseOnDevice(
          unused,
        ).read('2 slices of pizza, 1 l water');

        final [pizza, water] = reading.result.items;
        expect(pizza.quantity, 2);
        expect(pizza.unit, isNull);
        expect(water.query, 'water');
        expect(water.quantity, 1000);
        expect(water.unit, 'ml');
        expect(water.portion, isNull);
      },
    );

    test('a measured amount goes only to the food it measured', () async {
      // `tea` is inside `steak`; a substring test gave the tea 200 g.
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(
          items: [
            ParsedMealItem(query: 'tea', quantity: 1, portion: 'cup'),
            ParsedMealItem(query: 'steak', quantity: 200, unit: 'g'),
          ],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('a cup of tea, 200 g steak');

      final [tea, steak] = reading.result.items;
      expect(tea.quantity, 1);
      expect(tea.unit, isNull);
      expect(tea.portion, 'cup');
      expect(steak.quantity, 200);
      expect(steak.unit, 'g');
    });

    test('an amount the parser cannot place stays with the model', () async {
      // The parser reads `100g oats with 250 ml milk` as one row of 100 g,
      // which names both foods. Whose 100 g it is cannot be told from that.
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(
          items: [
            ParsedMealItem(query: 'milk', quantity: 250, unit: 'ml'),
            ParsedMealItem(query: 'oats', quantity: 100, unit: 'g'),
          ],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('100g oats with 250 ml milk');

      final [milk, oats] = reading.result.items;
      expect(milk.quantity, 250);
      expect(milk.unit, 'ml');
      expect(oats.quantity, 100);
      expect(oats.unit, 'g');
    });

    test('a row that names only part of a parser row takes nothing from '
        'it', () async {
      // The parser's one row is `oats with 250 ml milk`, at 100 g. `milk`
      // is in it; that does not make the 100 g the milk's.
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(
          items: [
            ParsedMealItem(query: 'oatmeal', quantity: 100, unit: 'g'),
            ParsedMealItem(query: 'milk', quantity: 250, unit: 'ml'),
          ],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('100g oats with 250 ml milk');

      final [oatmeal, milk] = reading.result.items;
      expect(oatmeal.quantity, 100);
      expect(milk.quantity, 250);
      expect(milk.unit, 'ml');
    });

    test('rows the model merged keep the model\'s total', () async {
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(
          items: [ParsedMealItem(query: 'rice', quantity: 300, unit: 'g')],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('100g rice, 200g rice');

      expect(reading.result.items.single.quantity, 300);
    });

    test('a food the model dropped does not lend its amount to another '
        'that names it', () async {
      // The parser reads `rice` at 100 g and `rice pudding` at nothing.
      // The model kept only the pudding, whose name holds `rice`.
      onDevice = _FakeOnDevice(
        result: const MealTextParseResult(
          items: [ParsedMealItem(query: 'rice pudding')],
          errors: [],
        ),
      );

      final reading = await useCaseOnDevice(
        unused,
      ).read('100g rice, rice pudding');

      expect(reading.result.items.single.quantity, isNull);
      expect(reading.result.items.single.unit, isNull);
    });

    test('is warmed only when it will be the first to read', () async {
      await useCaseOnDevice(unused).prewarmOnDevice();
      expect(onDevice.prewarms, 1);

      await credentials.writeApiKey('sk-test');
      await useCaseOnDevice(unused).prewarmOnDevice();
      expect(onDevice.prewarms, 1);
    });
  });

  group('correcting a food name nothing matched', () {
    Future<String?> correct(_FakeOnDevice onDevice, String name) =>
        CorrectFoodNameUseCase(
          credentials,
          onDevice: onDevice,
        ).correct(name, localeCode: 'en');

    test('returns the respelling to search for', () async {
      final onDevice = _FakeOnDevice(respelling: 'Chicken Schnitzel');

      expect(await correct(onDevice, 'chicken snitzchel'), 'Chicken Schnitzel');
      expect(onDevice.sawAvailabilityLocale, 'en');
    });

    test('is not asked while Use Apple Intelligence is off', () async {
      await credentials.setOnDeviceEnabled(false);
      final onDevice = _FakeOnDevice(respelling: 'chicken schnitzel');

      expect(await correct(onDevice, 'chicken snitzchel'), isNull);
      expect(onDevice.respellings, 0);
    });

    test('is not asked when the device cannot run it', () async {
      final onDevice = _FakeOnDevice(respelling: 'chicken schnitzel')
        ..answer = OnDeviceModelAvailability.unsupportedLocale;

      expect(await correct(onDevice, 'chicken snitzchel'), isNull);
      expect(onDevice.respellings, 0);
    });

    test('an answer that only changes the case is no respelling', () async {
      final onDevice = _FakeOnDevice(respelling: 'Chicken Caesar Salad');

      expect(await correct(onDevice, 'chicken caesar salad'), isNull);
    });

    test('an answer that names another food is refused', () async {
      expect(await correct(_FakeOnDevice(respelling: 'tuna'), 'tofu'), isNull);
      expect(
        await correct(_FakeOnDevice(respelling: 'meatloaf'), 'Leberkäse'),
        isNull,
      );
    });

    test('a word that did not change does not widen the allowance for one '
        'that did', () async {
      expect(
        await correct(_FakeOnDevice(respelling: 'fried tuna'), 'fried tofu'),
        isNull,
      );
      expect(
        await correct(
          _FakeOnDevice(respelling: 'mashed potatoes'),
          'mashed potato’s',
        ),
        'mashed potatoes',
      );
    });

    test('a failure keeps the name as typed, in silence', () async {
      final onDevice = _FakeOnDevice(
        throws: const MealInterpreterException('timeout'),
      );

      expect(await correct(onDevice, 'chicken snitzchel'), isNull);
    });
  });
}

/// A device model whose availability, answer and failure a test sets.
class _FakeOnDevice implements OnDeviceMealReader {
  OnDeviceModelAvailability answer = OnDeviceModelAvailability.available;
  final MealTextParseResult? result;
  final Object? throws;
  final String? respelling;

  var reviews = 0;
  var prewarms = 0;
  var respellings = 0;
  String? sawInput;
  MealTextParseResult? sawDraft;
  String? sawLocale;
  String? sawAvailabilityLocale;

  _FakeOnDevice({this.result, this.throws, this.respelling});

  @override
  Future<OnDeviceModelAvailability> availability({String? localeCode}) async {
    sawAvailabilityLocale = localeCode;
    return answer;
  }

  @override
  Future<void> prewarm() async => prewarms++;

  @override
  Future<MealTextParseResult> review(
    String input,
    MealTextParseResult draft, {
    String? localeCode,
  }) async {
    reviews++;
    sawInput = input;
    sawDraft = draft;
    sawLocale = localeCode;
    if (throws != null) throw throws!;
    return result!;
  }

  @override
  Future<String> correctFoodName(String name) async {
    respellings++;
    if (throws != null) throw throws!;
    return respelling ?? name;
  }
}
