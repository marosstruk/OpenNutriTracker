import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opennutritracker/features/add_meal/data/platform_on_device_meal_reader.dart';
import 'package:opennutritracker/features/add_meal/domain/meal_items_api.dart';
import 'package:opennutritracker/features/add_meal/domain/on_device_meal_reader.dart';
import 'package:opennutritracker/features/add_meal/util/meal_text_parser.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = PlatformOnDeviceMealReader.defaultChannel;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final reader = PlatformOnDeviceMealReader();

  void answer(Future<Object?> Function(MethodCall call) handler) =>
      messenger.setMockMethodCallHandler(channel, handler);

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  const draft = MealTextParseResult(
    items: [ParsedMealItem(query: 'two eggs and a slice of toast')],
    errors: [],
  );

  group('with no native side', () {
    // Android, a widget test, iOS before 26: nothing registered the channel.
    test('reads as unavailable', () async {
      expect(
        await reader.availability(localeCode: 'en'),
        OnDeviceModelAvailability.unavailable,
      );
    });

    test('refuses to review rather than hanging or crashing', () async {
      await expectLater(
        reader.review('toast', draft),
        throwsA(isA<MealInterpreterException>()),
      );
    });

    test('prewarm is a quiet no-op', () async {
      await reader.prewarm();
    });
  });

  test('passes the locale and maps the native availability answer', () async {
    Object? sawArguments;
    var reply = 'appleIntelligenceNotEnabled';
    answer((call) async {
      sawArguments = call.arguments;
      return reply;
    });

    expect(
      await reader.availability(localeCode: 'de'),
      OnDeviceModelAvailability.appleIntelligenceNotEnabled,
    );
    expect(sawArguments, {'localeCode': 'de'});

    // A reason a later OS adds must not read as "available".
    reply = 'somethingNew';
    expect(await reader.availability(), OnDeviceModelAvailability.unavailable);
  });

  group('review', () {
    late Map<Object?, Object?> sent;

    void reply(String json) => answer((call) async {
      expect(call.method, 'generate');
      sent = call.arguments as Map<Object?, Object?>;
      return json;
    });

    test('asks for the foods first, then the shared schema in order, with no '
        'nutrition field', () async {
      reply('{"items": []}');

      await reader.review('two eggs and a slice of toast', draft);

      final root = sent['schema']! as Map;
      final top = (root['properties'] as List).cast<Map>();
      expect(top.map((p) => p['name']), ['foods', 'items']);
      final items = top.last;
      final item = (items['schema'] as Map)['items'] as Map;
      final properties = (item['properties'] as List).cast<Map>();
      expect(properties.map((p) => p['name']), [
        'query',
        'quantity',
        'unit',
        'portion',
      ]);
      expect(
        properties.where((p) => p['required'] == true).map((p) => p['name']),
        ['query'],
      );

      final source =
          ((mealItemsToolSchema['properties'] as Map)['items'] as Map)['items']
              as Map;
      final unit = properties.singleWhere((p) => p['name'] == 'unit');
      expect(
        (unit['schema'] as Map)['enum'],
        ((source['properties'] as Map)['unit'] as Map)['enum'],
      );
    });

    test('carries the rules, the draft and the line', () async {
      reply('{"items": []}');

      await reader.review(
        'two eggs and a slice of toast',
        draft,
        localeCode: 'en',
      );

      expect(
        sent['instructions'],
        startsWith(PlatformOnDeviceMealReader.instructions),
      );
      expect(sent['instructions'], contains('"en"'));
      expect(
        sent['prompt'],
        allOf(
          contains('"query":"two eggs and a slice of toast"'),
          endsWith('two eggs and a slice of toast'),
        ),
      );
      expect(sent['timeoutMs'], reader.timeout.inMilliseconds);
    });

    test('holds the reply to the same bounds as a hosted model', () async {
      reply('''
{"items": [
  {"query": "egg", "quantity": 2, "calories": 155},
  {"query": "toast", "quantity": 1, "unit": "g", "portion": "slice"},
  {"query": "rice", "quantity": 20000}
]}''');

      final result = await reader.review(
        'two eggs and a slice of toast and rice',
        draft,
      );

      expect(result.items.map((i) => i.query), ['egg', 'toast']);
      expect(result.items[0].quantity, 2);
      // The user wrote no unit, so one in the reply is a guess and goes.
      expect(result.items[1].unit, isNull);
      expect(result.items[1].portion, 'slice');
      expect(result.errors.single, isA<QuantityTooLargeError>());
    });

    test('a count of 1 nothing in the line supports goes', () async {
      // As the model answered: a mashed potato nobody counted, which the
      // food's first portion turned into one 450 g pack.
      reply('''
{"items": [
  {"query": "chicken schnitzel", "quantity": 1, "portion": "serving"},
  {"query": "mashed potatoes", "quantity": 1},
  {"query": "toast", "quantity": 1, "portion": "slice"},
  {"query": "eggs", "quantity": 2}
]}''');

      final result = await reader.review(
        'chicken schnitzel with mashed potatoes, a slice of toast, two eggs',
        draft,
      );

      final [schnitzel, potatoes, toast, eggs] = result.items;
      expect(schnitzel.quantity, isNull);
      expect(potatoes.quantity, isNull);
      // A measure the model names is a count the user gave.
      expect(toast.quantity, 1);
      expect(eggs.quantity, 2);
    });

    test('a 1 the user typed stays', () async {
      reply('{"items": [{"query": "apple", "quantity": 1}]}');

      final result = await reader.review('1x apple', draft);

      expect(result.items.single.quantity, 1);
    });

    test('a 1 vouches only for the food it was written for', () async {
      reply('''
{"items": [
  {"query": "egg", "quantity": 1},
  {"query": "mashed potatoes", "quantity": 1}
]}''');

      final [egg, potatoes] = (await reader.review(
        '1 egg with mashed potatoes',
        draft,
      )).items;

      expect(egg.quantity, 1);
      expect(potatoes.quantity, isNull);
    });

    test('a 1 vouches only for the whole name it was written for', () async {
      reply('''
{"items": [
  {"query": "chicken breast", "quantity": 1},
  {"query": "chicken soup", "quantity": 1},
  {"query": "applesauce", "quantity": 1},
  {"query": "peaches", "quantity": 1},
  {"query": "egg", "quantity": 1}
]}''');

      final [breast, soup, applesauce, peaches, egg] = (await reader.review(
        '1 chicken breast with chicken soup, 1 apple with applesauce, '
        '1 peach, 1 large egg',
        draft,
      )).items;

      expect(breast.quantity, 1);
      expect(soup.quantity, isNull);
      expect(applesauce.quantity, isNull);
      expect(peaches.quantity, 1, reason: 'a plural names the same food');
      expect(egg.quantity, 1, reason: 'a word may come between');
    });

    test('a decimal is not a 1', () async {
      reply('{"items": [{"query": "crackers", "quantity": 1}]}');

      final result = await reader.review('0.1 l milk and crackers', draft);

      expect(result.items.single.quantity, isNull);
    });

    test('a total it cannot confirm comes back marked', () async {
      // `100g rice, 200g rice` merged into one row: the text states neither
      // 300 nor its unit. Unmarked, 300 is a count: 300 servings of rice.
      reply('{"items": [{"query": "rice", "quantity": 300, "unit": "g"}]}');

      final result = await reader.review('100g rice, 200g rice', draft);

      expect(result.items.single.quantity, 300);
      expect(result.items.single.unit, isNull);
      expect(result.items.single.unitUnconfirmed, isTrue);
    });

    test('a native failure carries its code and not the line', () async {
      answer((call) async => throw PlatformException(code: 'guardrail'));

      final error = await reader
          .review('my secret meal', draft)
          .then<Object?>((_) => null, onError: (Object e) => e);

      expect(error, isA<MealInterpreterException>());
      final exception = error! as MealInterpreterException;
      expect(exception.failure, MealInterpreterFailure.rejected);
      expect(exception.toString(), isNot(contains('secret')));
    });

    test('a reply that is not the asked-for object fails', () async {
      reply('[1, 2, 3]');

      await expectLater(
        reader.review('toast', draft),
        throwsA(isA<MealInterpreterException>()),
      );
    });
  });

  group('correctFoodName', () {
    test('asks its own question about one name, and returns the '
        'answer', () async {
      late Map<Object?, Object?> sent;
      answer((call) async {
        expect(call.method, 'generate');
        sent = call.arguments as Map<Object?, Object?>;
        return '{"name": "Chicken Schnitzel"}';
      });

      expect(
        await reader.correctFoodName(' chicken snitzchel '),
        'Chicken Schnitzel',
      );
      expect(
        sent['instructions'],
        PlatformOnDeviceMealReader.correctionInstructions,
      );
      expect(sent['prompt'], 'Food name:\nchicken snitzchel');
      final properties = ((sent['schema']! as Map)['properties'] as List)
          .cast<Map>();
      expect(properties.map((p) => p['name']), ['name']);
      expect(
        sent['timeoutMs'],
        PlatformOnDeviceMealReader.correctionTimeout.inMilliseconds,
      );
    });

    test('a reply without a name fails', () async {
      answer((call) async => '{"items": []}');

      await expectLater(
        reader.correctFoodName('snitzchel'),
        throwsA(isA<MealInterpreterException>()),
      );
    });
  });
}
