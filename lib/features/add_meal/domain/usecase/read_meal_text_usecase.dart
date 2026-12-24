import 'package:logging/logging.dart';
import 'package:opennutritracker/core/utils/ai_credential_storage.dart';
import 'package:opennutritracker/features/add_meal/domain/meal_text_interpreter.dart';
import 'package:opennutritracker/features/add_meal/domain/on_device_meal_reader.dart';
import 'package:opennutritracker/features/add_meal/util/meal_text_parser.dart';

/// A model failure the user can act on, and which will not fix itself.
///
/// **Transient failures are deliberately absent.** A dropped connection or a
/// rate limit resolves on its own, and a notice that fires for those becomes
/// noise people learn to ignore — which would cost it the value it has for
/// the two that never resolve on their own. Silence is the right answer to a
/// blip and the wrong answer to a wrong key.
enum MealTextModelFailure {
  /// The provider rejected the credential. Permanent until the key changes.
  ///
  /// Found on a Pixel 6: a mistyped key produced a plausible screen of
  /// parser rows and no indication whatsoever, discoverable only in
  /// `adb logcat`. Every request still made the round trip.
  auth,

  /// Nothing can serve the configured model. Permanent until it changes.
  unsupported,

  /// The account cannot pay. Announced rather than swallowed: a fallback
  /// reader still produced the rows, but this one is actionable and will not
  /// clear on its own, so saying nothing means the model silently stays off.
  billing,

  /// The server was given the full budget and still did not answer.
  ///
  /// Belongs here, beside three permanent failures, because of *which*
  /// budget. Only a server the user runs classifies a timeout this way, and
  /// only after 120 seconds — six times what a hosted API gets. A cold model
  /// load does not reach that; hardware that cannot serve the chosen model
  /// does, and will again tomorrow, which is exactly the "will not fix
  /// itself" test this enum applies.
  ///
  /// The alternative was silence, and #774 is what silence looked like: the
  /// user waits, the model is never mentioned again, and rows appear that
  /// look no different from rows the model produced.
  timeout,

  /// The app refused to send: plaintext, to an address that is not private.
  ///
  /// The most important one in this list to say out loud, because it is the
  /// only failure here the *app* caused. Silence would mean a user whose
  /// server is at `http://` on the open internet gets fallback rows forever
  /// and never learns their configuration is one the app will not honour.
  insecureDestination,
}

/// Which reader produced a [MealTextReading].
enum MealTextReader {
  /// The deterministic parser, on its own.
  parser,

  /// A model the user configured: a hosted provider, or a server they run.
  remoteModel,

  /// The model that ships with the device, checking the parser's draft.
  onDeviceModel,
}

/// What a line of meal text turned into, and which reader produced it.
class MealTextReading {
  final MealTextParseResult result;

  /// Drives the review screen's marker, so the user can see which rows a
  /// machine interpreted — the confirmation step is only meaningful if you
  /// know what you are confirming.
  final MealTextReader reader;

  /// True when a model read the line, wherever that model ran.
  bool get usedModel => reader != MealTextReader.parser;

  /// Set when the configured model was asked and could not answer for a
  /// reason worth reporting. Null covers both "it answered" and "it failed in
  /// a way that may well work next time".
  ///
  /// The rows are the parser's, or the on-device model's, either way: this
  /// reports *why the configured reader was not used*, and never withholds a
  /// result.
  final MealTextModelFailure? modelFailure;

  const MealTextReading(this.result, {required this.reader, this.modelFailure});
}

/// Decides which reader reads a line, and always returns something.
///
/// The order is the configured model, then the device's own model, then the
/// deterministic parser — and the parser runs first regardless, because the
/// device's model is handed its draft to check, and because it is what every
/// failure lands on.
///
/// The policy lives here rather than in the bloc so it can be tested without
/// a widget tree, and so the bloc keeps one collaborator instead of three.
///
/// Falling back rather than failing is the whole point. A missing key, a
/// disabled switch, no network, a rejected credential, a rate limit, a
/// changed API — every one of them lands the user on exactly the experience
/// they had before tier 1b existed, with no error to dismiss. A model is
/// an improvement to a working feature, never a dependency of it.
class ReadMealTextUseCase {
  static final _log = Logger('ReadMealTextUseCase');

  final AiCredentialStorage _credentials;

  /// Builds an interpreter around a key. A factory rather than an instance
  /// because the credential is read per call and should not be captured for
  /// the lifetime of a singleton.
  final MealTextInterpreter Function(AiSelection selection) _interpreterFactory;

  /// Null where the app has no on-device model to ask, which reads exactly
  /// as it did before one existed.
  final OnDeviceMealReader? _onDevice;

  ReadMealTextUseCase(
    this._credentials,
    this._interpreterFactory, {
    OnDeviceMealReader? onDevice,
  }) : _onDevice = onDevice;

  Future<MealTextReading> read(String input, {String? localeCode}) async {
    final parsed = parseMealText(input);
    MealTextModelFailure? modelFailure;

    final selection = await _credentials.readSelection();
    if (selection != null) {
      try {
        final interpreted = await _interpreterFactory(
          selection,
        ).interpret(input, localeCode: localeCode);

        // An empty list is an *answer*, not a failure: the model was asked
        // to find food and reported there is none. Overriding it with the
        // parser discards that judgment, and the parser will happily turn
        // any sentence into a query — on a Pixel 6, "meine Steuererklärung
        // und ein Tacker" came back as a cheese-roll match the user had to
        // skip.
        //
        // The fallback below is for a model that could not answer. This is
        // a model that did.
        return MealTextReading(interpreted, reader: MealTextReader.remoteModel);
      } on MealInterpreterException catch (e) {
        // Logged without the input: the line the user typed is the one thing
        // in this flow that should not reach a log.
        _log.info('Interpreter unavailable, falling back: ${e.reason}');
        // What changes is whether the user is told why the configured model
        // did not produce the rows — and that is worth saying exactly when
        // saying it again tomorrow would not help.
        modelFailure = switch (e.failure) {
          MealInterpreterFailure.auth => MealTextModelFailure.auth,
          MealInterpreterFailure.unsupported =>
            MealTextModelFailure.unsupported,
          MealInterpreterFailure.billing => MealTextModelFailure.billing,
          MealInterpreterFailure.timeout => MealTextModelFailure.timeout,
          MealInterpreterFailure.insecureDestination =>
            MealTextModelFailure.insecureDestination,
          // Silent by design: a notice that would say the same thing
          // tomorrow is not worth interrupting for.
          MealInterpreterFailure.rejected ||
          MealInterpreterFailure.transient => null,
        };
      } catch (e, stackTrace) {
        // An interpreter that throws something unexpected is a bug, but it
        // must not cost the user their meal entry.
        _log.severe('Interpreter failed unexpectedly', e, stackTrace);
      }
    }

    final reviewed = await _reviewOnDevice(input, parsed, localeCode);
    if (reviewed != null) {
      return MealTextReading(
        reviewed,
        reader: MealTextReader.onDeviceModel,
        modelFailure: modelFailure,
      );
    }
    return MealTextReading(
      parsed,
      reader: MealTextReader.parser,
      modelFailure: modelFailure,
    );
  }

  /// Whether the device's own model would be asked about a line right now,
  /// should the configured one not answer. See [mayAskOnDevice].
  Future<bool> readsOnDevice({String? localeCode}) =>
      mayAskOnDevice(_onDevice, _credentials, localeCode: localeCode);

  /// Loads the device's model ahead of a read that will ask it first, so the
  /// first line of the session does not also wait for it to load.
  Future<void> prewarmOnDevice({String? localeCode}) async {
    if (await _credentials.readSelection() != null) return;
    if (!await readsOnDevice(localeCode: localeCode)) return;
    await _onDevice!.prewarm();
  }

  /// The device's model's correction of [draft], or null to keep [draft].
  ///
  /// Every failure is silent. Nothing about it is the user's to fix — the
  /// device either has the model or it does not — and the parser's rows are
  /// already a working answer.
  Future<MealTextParseResult?> _reviewOnDevice(
    String input,
    MealTextParseResult draft,
    String? localeCode,
  ) async {
    if (input.trim().isEmpty) return null;
    if (!await readsOnDevice(localeCode: localeCode)) return null;
    try {
      // An empty list is honoured here for the same reason as above: the
      // model was shown the draft and judged none of it to be food.
      final reviewed = await _onDevice!.review(
        input,
        draft,
        localeCode: localeCode,
      );
      return _keepMeasuredAmounts(reviewed, draft);
    } on MealInterpreterException catch (e) {
      _log.info('On-device model unavailable, using the parser: ${e.reason}');
      return null;
    } catch (e, stackTrace) {
      _log.severe('On-device model failed unexpectedly', e, stackTrace);
      return null;
    }
  }

  /// [reviewed], with the parser's amount back on a food it measured.
  ///
  /// A number with a unit against it is the one thing the parser reads
  /// exactly, and the device's model has been seen to lose it: `1 l water`
  /// came back as a bare `1` with a portion of "liter", which logs one
  /// default serving. So a reviewed row for a food the parser measured takes
  /// the parser's amount, and keeps the model's name for it.
  ///
  /// Only where the match is certain, so a number never lands on a food it
  /// was not written for. The reviewed row has to name every word of the
  /// parser's row, in order, as whole words: a substring test gave `tea` the
  /// `200 g` of `steak`, and a looser word test gave `milk` the `100 g` of
  /// the parser's single `oats with 250 ml milk` row. And the pairing has to
  /// be one to one: a parser row more than one reviewed row could be, or a
  /// reviewed row more than one parser row could be — `100g rice, 200g rice`
  /// read as one `rice` — gives nothing back, and the model's own amounts
  /// stand. Parser rows with no amount count towards that too: in
  /// `100g rice, rice pudding` a model that dropped the rice leaves
  /// `rice pudding`, which is the pudding's row as much as the rice's, and
  /// must not take the rice's 100 g.
  static MealTextParseResult _keepMeasuredAmounts(
    MealTextParseResult reviewed,
    MealTextParseResult draft,
  ) {
    if (!draft.items.any((item) => item.unit != null)) return reviewed;
    final items = [...reviewed.items];
    final names = [for (final item in items) _words(item.query)];
    final covering = [
      for (final source in draft.items)
        [
          for (var i = 0; i < items.length; i++)
            if (_hasRun(names[i], _words(source.query))) i,
        ],
    ];
    var restored = false;
    for (var d = 0; d < draft.items.length; d++) {
      final source = draft.items[d];
      if (source.unit == null || covering[d].length != 1) continue;
      final target = covering[d].single;
      if (covering.where((rows) => rows.contains(target)).length != 1) {
        continue;
      }
      final item = items[target];
      if (item.quantity == source.quantity &&
          item.unit == source.unit &&
          item.portion == source.portion) {
        continue;
      }
      restored = true;
      items[target] = ParsedMealItem(
        query: item.query,
        quantity: source.quantity,
        unit: source.unit,
        portion: source.portion,
      );
    }
    if (!restored) return reviewed;
    return MealTextParseResult(items: items, errors: reviewed.errors);
  }

  static final _wordBreak = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  static List<String> _words(String text) => [
    for (final word in text.toLowerCase().split(_wordBreak))
      if (word.isNotEmpty) word,
  ];

  /// True when [run] occurs in [words] as consecutive whole words.
  static bool _hasRun(List<String> words, List<String> run) {
    if (run.isEmpty) return false;
    for (var start = 0; start + run.length <= words.length; start++) {
      var all = true;
      for (var i = 0; i < run.length && all; i++) {
        all = words[start + i] == run[i];
      }
      if (all) return true;
    }
    return false;
  }
}
