import Flutter
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The native end of `com.opennutritracker/on_device_model`, which
/// `lib/features/add_meal/data/platform_on_device_meal_reader.dart` calls to
/// have the parser's reading of a typed meal checked.
///
/// Apple's on-device `SystemLanguageModel` only, never Private Cloud Compute,
/// so nothing sent here leaves the device. Before iOS 26, or when built with
/// an SDK that has no FoundationModels, every call answers "unavailable" and
/// the app keeps the parser's rows.
///
/// Neither the prompt nor the reply is ever logged or put in an error: a
/// failure carries a code and nothing else. Dart applies the schema and bounds
/// checks again to whatever comes back.
final class OnDeviceModelChannel: NSObject, FlutterPlugin {
  /// Held so a prewarm is not dropped along with the session that asked for
  /// it. Typed loosely because `LanguageModelSession` does not exist before
  /// iOS 26.
  private var warmSession: AnyObject?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.opennutritracker/on_device_model",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(OnDeviceModelChannel(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "availability":
      result(availability(localeCode: args["localeCode"] as? String))
    case "prewarm":
      prewarm()
      result(nil)
    case "generate":
      generate(args, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func availability(localeCode: String?) -> String {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *) {
      let model = SystemLanguageModel.default
      switch model.availability {
      case .available:
        if let localeCode, !model.supportsLocale(Locale(identifier: localeCode)) {
          return "unsupportedLocale"
        }
        return "available"
      case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible: return "deviceNotEligible"
        case .appleIntelligenceNotEnabled: return "appleIntelligenceNotEnabled"
        case .modelNotReady: return "modelNotReady"
        @unknown default: return "unavailable"
        }
      }
    }
    #endif
    return "unavailable"
  }

  private func prewarm() {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *), SystemLanguageModel.default.isAvailable {
      let session = LanguageModelSession(model: .default)
      session.prewarm()
      warmSession = session
    }
    #endif
  }

  private func generate(_ args: [String: Any], result: @escaping FlutterResult) {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *) {
      guard let instructions = args["instructions"] as? String,
            let prompt = args["prompt"] as? String,
            let schemaNode = args["schema"] as? [String: Any]
      else {
        result(Self.failure("badArguments"))
        return
      }
      guard SystemLanguageModel.default.isAvailable else {
        result(Self.failure("unavailable"))
        return
      }
      let schema: GenerationSchema
      do {
        schema = try GenerationSchema(
          root: Self.dynamicSchema(schemaNode, name: "MealItems"),
          dependencies: []
        )
      } catch {
        result(Self.failure("unsupportedSchema"))
        return
      }
      let timeoutMs = (args["timeoutMs"] as? NSNumber)?.intValue ?? 20_000
      warmSession = nil

      Task {
        let reply = await Self.respond(
          instructions: instructions,
          prompt: prompt,
          schema: schema,
          timeoutMs: timeoutMs
        )
        // Channel replies belong on the platform thread.
        DispatchQueue.main.async { result(reply) }
      }
      return
    }
    #endif
    result(Self.failure("unavailable"))
  }

  private static func failure(_ code: String) -> FlutterError {
    FlutterError(code: code, message: nil, details: nil)
  }

  #if canImport(FoundationModels)
  /// The JSON string of the generated object, or a [FlutterError] carrying a
  /// code. A fresh session each time: a meal line has nothing to remember
  /// from the last one, and a transcript would only fill the context window.
  @available(iOS 26.0, *)
  private static func respond(
    instructions: String,
    prompt: String,
    schema: GenerationSchema,
    timeoutMs: Int
  ) async -> Any {
    let session = LanguageModelSession(model: .default, instructions: instructions)
    // Ends in the JSON string, which is Sendable, rather than the response,
    // which is not, so nothing non-Sendable crosses between tasks.
    let work = Task {
      try await session.respond(
        to: prompt,
        schema: schema,
        // Greedy: the same line should read the same way twice.
        options: GenerationOptions(sampling: .greedy)
      ).content.jsonString
    }
    let timer = Task {
      try await Task.sleep(nanoseconds: UInt64(max(timeoutMs, 0)) * 1_000_000)
      work.cancel()
    }
    defer { timer.cancel() }

    do {
      return try await work.value
    } catch {
      return failure(work.isCancelled ? "timeout" : code(for: error))
    }
  }

  @available(iOS 26.0, *)
  private static func code(for error: Error) -> String {
    guard let error = error as? LanguageModelSession.GenerationError else {
      return error is CancellationError ? "cancelled" : "failed"
    }
    switch error {
    case .exceededContextWindowSize: return "contextWindow"
    case .assetsUnavailable: return "assetsUnavailable"
    case .guardrailViolation: return "guardrail"
    case .unsupportedGuide: return "unsupportedSchema"
    case .unsupportedLanguageOrLocale: return "unsupportedLocale"
    case .decodingFailure: return "decoding"
    case .rateLimited: return "rateLimited"
    case .concurrentRequests: return "concurrentRequests"
    case .refusal: return "refusal"
    @unknown default: return "failed"
    }
  }

  private struct UnsupportedSchema: Error {}

  /// Builds a generation schema from the form Dart's `channelSchema` sends:
  /// JSON Schema, with each object's properties as an ordered list so the
  /// model writes them in the order Dart chose. Only the constructs that
  /// schema uses are understood; anything else fails the request rather than
  /// being guessed at.
  @available(iOS 26.0, *)
  private static func dynamicSchema(
    _ node: [String: Any],
    name: String
  ) throws -> DynamicGenerationSchema {
    switch node["type"] as? String {
    case "object":
      let properties = try (node["properties"] as? [[String: Any]] ?? []).map {
        property -> DynamicGenerationSchema.Property in
        guard let propertyName = property["name"] as? String,
              let schema = property["schema"] as? [String: Any]
        else { throw UnsupportedSchema() }
        return DynamicGenerationSchema.Property(
          name: propertyName,
          description: schema["description"] as? String,
          schema: try dynamicSchema(schema, name: "\(name)_\(propertyName)"),
          isOptional: !((property["required"] as? Bool) ?? false)
        )
      }
      return DynamicGenerationSchema(
        name: name,
        description: node["description"] as? String,
        properties: properties
      )
    case "array":
      guard let items = node["items"] as? [String: Any] else {
        throw UnsupportedSchema()
      }
      return DynamicGenerationSchema(
        arrayOf: try dynamicSchema(items, name: "\(name)_item")
      )
    case "string":
      if let choices = node["enum"] as? [String] {
        // The description travels on the property; repeating it here would
        // spend the model's context on saying it twice.
        return DynamicGenerationSchema(name: name, anyOf: choices)
      }
      return DynamicGenerationSchema(type: String.self)
    case "number":
      return DynamicGenerationSchema(type: Double.self)
    case "integer":
      return DynamicGenerationSchema(type: Int.self)
    case "boolean":
      return DynamicGenerationSchema(type: Bool.self)
    default:
      throw UnsupportedSchema()
    }
  }
  #endif
}
