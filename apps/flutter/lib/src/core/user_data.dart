/// Encrypted email templates and signatures; port of
/// crates/pebble-mail/src/user_data.rs plus the session facade in
/// session/user_data.rs. Values live in secure_user_data under
/// `email_templates` / `email_signatures` /
/// `email_signature_formatting`, legacy-compatible. Deviation:
/// Rust writes the two signature keys in one encrypted batch;
/// here they are stored sequentially (a crash between them can
/// leave formatting one step behind the plain signature, which
/// getSignatureContent tolerates by matching body_text).
library;

import 'dart:convert';

import 'credential_store.dart';
import 'raw_message.dart';
import 'snippet.dart';
import 'store_write.dart';
import 'thread.dart';

const emailTemplatesKey = 'email_templates';
const emailSignaturesKey = 'email_signatures';
const emailSignatureFormattingKey = 'email_signature_formatting';

class EmailTemplate {
  const EmailTemplate({
    required this.id,
    required this.name,
    required this.subject,
    required this.body,
    required this.bodyText,
    required this.createdAt,
  });

  final String id;
  final String name;
  final String subject;

  /// The stored body (HTML for the legacy editor).
  final String body;
  final String? bodyText;
  final int createdAt;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'subject': subject,
        'body': body,
        if (bodyText != null) 'bodyText': bodyText,
        'createdAt': createdAt,
      };

  static EmailTemplate fromJson(Map<String, dynamic> json) => EmailTemplate(
        id: json['id'] as String,
        name: json['name'] as String,
        subject: json['subject'] as String,
        body: json['body'] as String,
        bodyText: json['bodyText'] as String?,
        createdAt: (json['createdAt'] as num).toInt(),
      );
}

class SaveEmailTemplateRequest {
  const SaveEmailTemplateRequest({
    required this.name,
    required this.subject,
    required this.body,
    this.bodyText,
    this.deduplicateByContent = false,
  });

  final String name;
  final String subject;
  final String body;
  final String? bodyText;
  final bool deduplicateByContent;
}

class EmailSignatureContent {
  const EmailSignatureContent({required this.bodyText, required this.bodyHtml});

  final String bodyText;
  final String? bodyHtml;

  Map<String, dynamic> toJson() => {
        'body_text': bodyText,
        'body_html': bodyHtml,
      };

  static EmailSignatureContent fromJson(Map<String, dynamic> json) =>
      EmailSignatureContent(
        bodyText: json['body_text'] as String,
        bodyHtml: json['body_html'] as String?,
      );
}

class UserDataService {
  UserDataService(this.creds);

  final CredentialStore creds;

  Future<T?> _decryptJson<T>(String key, T Function(Object? json) parse) async {
    final bytes = await creds.loadSecureUserData(key);
    if (bytes == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw StateError('Invalid secure user data for $key: $e');
    }
    try {
      return parse(decoded);
    } catch (e) {
      throw StateError('Invalid secure user data for $key: $e');
    }
  }

  Future<void> _encryptJson(String key, Object? value) async {
    await creds.storeSecureUserData(key, utf8.encode(jsonEncode(value)));
  }

  Future<List<EmailTemplate>> listTemplates() async {
    final parsed = await _decryptJson<List<EmailTemplate>>(emailTemplatesKey, (json) {
      if (json is! List) throw const FormatException('templates must be a list');
      return [
        for (final entry in json)
          EmailTemplate.fromJson(entry as Map<String, dynamic>),
      ];
    });
    return parsed ?? [];
  }

  Future<EmailTemplate> saveTemplate(SaveEmailTemplateRequest request) async {
    _validateTemplate(request);
    final name = request.name.trim();
    if (name.isEmpty) {
      throw MailValidationError('Template name cannot be empty');
    }
    final templates = await listTemplates();
    if (request.deduplicateByContent) {
      for (final existing in templates) {
        if (existing.name == name &&
            existing.subject == request.subject &&
            existing.body == request.body) {
          return existing;
        }
      }
    }
    final saved = EmailTemplate(
      id: newId(),
      name: name,
      subject: request.subject,
      body: request.body,
      bodyText: request.bodyText,
      createdAt: PebbleStoreWriter.nowSeconds(),
    );
    templates.add(saved);
    await _encryptJson(emailTemplatesKey, [for (final t in templates) t.toJson()]);
    return saved;
  }

  Future<EmailTemplate> updateTemplate(String id, SaveEmailTemplateRequest request) async {
    if (id.isEmpty || id.length > 512 || id.runes.any((r) => r < 0x20 || r == 0x7f)) {
      throw MailValidationError('The template is too large or invalid');
    }
    _validateTemplate(request);
    final name = request.name.trim();
    if (name.isEmpty) {
      throw MailValidationError('Template name cannot be empty');
    }
    final templates = await listTemplates();
    final index = templates.indexWhere((t) => t.id == id);
    if (index < 0) {
      throw MailValidationError('Template is no longer available');
    }
    final saved = EmailTemplate(
      id: templates[index].id,
      name: name,
      subject: request.subject,
      body: request.body,
      bodyText: request.bodyText,
      createdAt: templates[index].createdAt,
    );
    templates[index] = saved;
    await _encryptJson(emailTemplatesKey, [for (final t in templates) t.toJson()]);
    return saved;
  }

  Future<void> deleteTemplate(String id) async {
    final templates = await listTemplates();
    templates.removeWhere((t) => t.id == id);
    if (templates.isEmpty) {
      creds.deleteSecureUserData(emailTemplatesKey);
    } else {
      await _encryptJson(emailTemplatesKey, [for (final t in templates) t.toJson()]);
    }
  }

  Future<Map<String, String>> _signatures() async {
    final parsed = await _decryptJson<Map<String, String>>(emailSignaturesKey, (json) {
      if (json is! Map) throw const FormatException('signatures must be an object');
      return {for (final e in json.entries) '${e.key}': e.value as String};
    });
    return parsed ?? {};
  }

  Future<Map<String, EmailSignatureContent>> _formatting() async {
    final parsed =
        await _decryptJson<Map<String, EmailSignatureContent>>(emailSignatureFormattingKey, (json) {
      if (json is! Map) throw const FormatException('formatting must be an object');
      return {
        for (final e in json.entries)
          '${e.key}': EmailSignatureContent.fromJson(e.value as Map<String, dynamic>),
      };
    });
    return parsed ?? {};
  }

  Future<String> getSignature(String accountId) async {
    final signatures = await _signatures();
    return signatures[accountId] ?? '';
  }

  Future<void> setSignature(String accountId, String signature) =>
      setSignatureContent(accountId, signature, null);

  Future<EmailSignatureContent> getSignatureContent(String accountId) async {
    final bodyText = await getSignature(accountId);
    final formatting = await _formatting();
    final saved = formatting[accountId];
    final bodyHtml =
        saved != null && saved.bodyText == bodyText && bodyText.isNotEmpty
            ? saved.bodyHtml
            : null;
    return EmailSignatureContent(bodyText: bodyText, bodyHtml: bodyHtml);
  }

  Future<void> setSignatureContent(
    String accountId,
    String signature,
    String? bodyHtml,
  ) async {
    if (signature.length > 64 * 1024 ||
        (bodyHtml != null && bodyHtml.length > 64 * 1024)) {
      throw MailValidationError('The signature is too large');
    }
    final signatures = await _signatures();
    final formatting = await _formatting();
    final effective = signature.trim().isEmpty ? '' : signature;
    formatting.remove(accountId);
    if (effective.isNotEmpty && bodyHtml != null) {
      formatting[accountId] =
          EmailSignatureContent(bodyText: effective, bodyHtml: bodyHtml);
    }
    // An explicit empty value prevents a late legacy import from
    // restoring a cleared signature.
    signatures[accountId] = effective;
    await _encryptJson(emailSignaturesKey, signatures);
    await _encryptJson(emailSignatureFormattingKey, {
      for (final e in formatting.entries) e.key: e.value.toJson(),
    });
  }

  Future<String> migrateSignatureIfAbsent(String accountId, String signature) async {
    if (signature.length > 64 * 1024) {
      throw MailValidationError('The signature is too large');
    }
    final signatures = await _signatures();
    final current = signatures[accountId];
    if (current != null) return current;
    final effective = signature.trim().isEmpty ? '' : signature;
    await setSignature(accountId, effective);
    return effective;
  }

  void _validateTemplate(SaveEmailTemplateRequest template) {
    if (template.name.runes.length > 256 ||
        template.name.runes.any((r) => r < 0x20 || r == 0x7f) ||
        template.subject.length > 16384 ||
        template.subject.runes.any((r) => r < 0x20 || r == 0x7f) ||
        template.body.length > 60 * 1024 * 1024 ||
        (template.bodyText != null && template.bodyText!.length > 10 * 1024 * 1024)) {
      throw MailValidationError('The template is too large or invalid');
    }
  }
}

/// template_body_from_text: escape new plain text once for the
/// legacy HTML editor.
String templateBodyFromText(String text) {
  final escaped = text
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('\n', '<br>');
  return '<pre>$escaped</pre>';
}

/// template_body_text: the stored plain text, or the body HTML
/// converted to text (via the snippet HTML stripper; Rust uses
/// mail-parser's html_to_text, a close equivalent).
String templateBodyText(EmailTemplate template) =>
    template.bodyText ?? stripHtmlForSnippet(template.body);
