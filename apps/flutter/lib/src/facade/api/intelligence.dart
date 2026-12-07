// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
enum AssistantAction { polish, proofread, translate, helpWrite }

enum AssistantLength { short, medium, long }

class AssistantResult {
  final String text;
  final String engine;
  final List<BilingualText> segments;

  const AssistantResult({
    required this.text,
    required this.engine,
    required this.segments,
  });

  @override
  int get hashCode => text.hashCode ^ engine.hashCode ^ segments.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AssistantResult &&
          runtimeType == other.runtimeType &&
          text == other.text &&
          engine == other.engine &&
          segments == other.segments;
}

enum AssistantTone { neutral, formal, friendly, concise }

class BilingualText {
  final String source;
  final String target;

  const BilingualText({required this.source, required this.target});

  @override
  int get hashCode => source.hashCode ^ target.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BilingualText &&
          runtimeType == other.runtimeType &&
          source == other.source &&
          target == other.target;
}

class ComposeAssistantRequest {
  final AssistantAction action;
  final String text;
  final String fromLang;
  final String toLang;
  final AssistantTone tone;
  final AssistantLength length;
  final String? context;

  const ComposeAssistantRequest({
    required this.action,
    required this.text,
    required this.fromLang,
    required this.toLang,
    required this.tone,
    required this.length,
    this.context,
  });

  @override
  int get hashCode =>
      action.hashCode ^
      text.hashCode ^
      fromLang.hashCode ^
      toLang.hashCode ^
      tone.hashCode ^
      length.hashCode ^
      context.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ComposeAssistantRequest &&
          runtimeType == other.runtimeType &&
          action == other.action &&
          text == other.text &&
          fromLang == other.fromLang &&
          toLang == other.toLang &&
          tone == other.tone &&
          length == other.length &&
          context == other.context;
}

class IntelligenceSettings {
  final ServiceConfiguration? ai;
  final ServiceConfiguration? translate;

  const IntelligenceSettings({this.ai, this.translate});

  @override
  int get hashCode => ai.hashCode ^ translate.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IntelligenceSettings &&
          runtimeType == other.runtimeType &&
          ai == other.ai &&
          translate == other.translate;
}

class ServiceConfiguration {
  final String provider;
  final String config;
  final bool enabled;

  const ServiceConfiguration({
    required this.provider,
    required this.config,
    required this.enabled,
  });

  @override
  int get hashCode => provider.hashCode ^ config.hashCode ^ enabled.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ServiceConfiguration &&
          runtimeType == other.runtimeType &&
          provider == other.provider &&
          config == other.config &&
          enabled == other.enabled;
}
