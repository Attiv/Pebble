/// Contacts session face and vCard import/export; ports of
/// crates/pebble-mail/src/session/contacts.rs and
/// crates/pebble-store/src/vcard.rs (vCard 3.0 only, 5 MiB /
/// 10,000-card limits, merge-on-import by address ownership).
///
/// This file deliberately avoids backslash escape literals
/// (they are built from code points) so the source stays
/// byte-exact through tooling.
library;

import 'dart:convert';

import 'raw_message.dart';
import 'store_write.dart';

const maxVcardBytes = 5 * 1024 * 1024;
const maxVcardContacts = 10000;
const maxImportErrors = 20;

final String _bs = String.fromCharCode(92);
final String _lf = String.fromCharCode(10);
final String _cr = String.fromCharCode(13);
final String _crlf = _cr + _lf;
final String _tab = String.fromCharCode(9);

class VcardImportResult {
  int created = 0;
  int merged = 0;
  int skipped = 0;
  int invalid = 0;
  final List<String> errors = [];
}

String unescapeVcardValue(String value) {
  final output = StringBuffer();
  final chars = value.runes.toList();
  var i = 0;
  while (i < chars.length) {
    final ch = chars[i];
    if (ch != 92) {
      output.writeCharCode(ch);
      i++;
      continue;
    }
    i++;
    if (i >= chars.length) {
      output.writeCharCode(92);
      break;
    }
    final next = chars[i];
    i++;
    if (next == 0x6e || next == 0x4e) {
      output.write(_lf);
    } else if (next == 92) {
      output.writeCharCode(92);
    } else if (next == 0x2c) {
      output.write(',');
    } else if (next == 0x3b) {
      output.write(';');
    } else {
      output.writeCharCode(next);
    }
  }
  return output.toString();
}

String escapeVcardValue(String value) {
  var out = value.replaceAll(_crlf, _lf).replaceAll(_cr, _lf);
  out = out.replaceAll(_bs, _bs + _bs);
  out = out.replaceAll(_lf, _bs + 'n');
  out = out.replaceAll(';', _bs + ';');
  out = out.replaceAll(',', _bs + ',');
  return out;
}

List<String> splitEscaped(String value, String separator) {
  final parts = <String>[];
  final current = StringBuffer();
  var escaped = false;
  for (final ch in value.runes) {
    final c = String.fromCharCode(ch);
    if (escaped) {
      current.write(_bs);
      current.write(c);
      escaped = false;
    } else if (c == _bs) {
      escaped = true;
    } else if (c == separator) {
      parts.add(current.toString());
      current.clear();
    } else {
      current.write(c);
    }
  }
  if (escaped) current.write(_bs);
  parts.add(current.toString());
  return parts;
}

(String, String)? splitOnceUnquoted(String value, String separator) {
  var quoted = false;
  var escaped = false;
  final runes = value.runes.toList();
  for (var i = 0; i < runes.length; i++) {
    final c = String.fromCharCode(runes[i]);
    if (escaped) {
      escaped = false;
      continue;
    }
    if (c == _bs) {
      escaped = true;
      continue;
    }
    if (c == '"') {
      quoted = !quoted;
      continue;
    }
    if (c == separator && !quoted) {
      return (
        String.fromCharCodes(runes.take(i)),
        String.fromCharCodes(runes.skip(i + 1)),
      );
    }
  }
  return null;
}

List<String> splitUnquoted(String value, String separator) {
  final parts = <String>[];
  var start = 0;
  var quoted = false;
  var escaped = false;
  for (var i = 0; i < value.length; i++) {
    final c = value[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (c == _bs) {
      escaped = true;
      continue;
    }
    if (c == '"') {
      quoted = !quoted;
      continue;
    }
    if (c == separator && !quoted) {
      parts.add(value.substring(start, i));
      start = i + 1;
    }
  }
  parts.add(value.substring(start));
  return parts;
}

String nameFromN(String value) {
  final fields = splitEscaped(value, ';');
  final decoded = [
    for (final field in fields) unescapeVcardValue(field).trim(),
  ];
  String? at(int index) => index < decoded.length ? decoded[index] : null;
  return [at(3), at(1), at(2), at(0), at(4)]
      .whereType<String>()
      .where((part) => part.isNotEmpty)
      .join(' ');
}

(String, bool) parseEmailHeader(String header) {
  final tokens = <String>{};
  for (final part in splitUnquoted(header, ';').skip(1)) {
    final split = splitOnceUnquoted(part, '=');
    final String? name;
    final String value;
    if (split != null) {
      name = split.$1.trim();
      value = split.$2.trim();
    } else {
      name = null;
      value = part.trim();
    }
    if (name != null && name.toLowerCase() != 'type') continue;
    var cleaned = value;
    if (cleaned.length >= 2 && cleaned.startsWith('"') && cleaned.endsWith('"')) {
      cleaned = cleaned.substring(1, cleaned.length - 1);
    }
    for (final token in cleaned.split(',')) {
      var t = token.trim();
      if (t.length >= 2 && t.startsWith('"') && t.endsWith('"')) {
        t = t.substring(1, t.length - 1);
      }
      t = t.toUpperCase();
      if (t.isNotEmpty) tokens.add(t);
    }
  }
  final label = tokens.contains('WORK')
      ? 'work'
      : (tokens.contains('HOME') || tokens.contains('PERSONAL'))
          ? 'personal'
          : 'other';
  return (label, tokens.contains('PREF'));
}

/// Parses one card's lines: (input, null) or (null, error).
(ContactInput?, String?) parseVcard(List<String> lines) {
  String? version;
  var displayName = '';
  var structuredName = '';
  final notes = <String>[];
  final parsedEmails = <(String, String, bool)>[];
  for (final line in lines) {
    final split = splitOnceUnquoted(line, ':');
    if (split == null) continue;
    final header = split.$1;
    final rawValue = split.$2;
    var property = splitUnquoted(header, ';').first;
    property = property.split('.').last.toUpperCase();
    switch (property) {
      case 'VERSION':
        version = rawValue.trim();
      case 'FN':
        displayName = unescapeVcardValue(rawValue).trim();
      case 'N':
        structuredName = nameFromN(rawValue);
      case 'NOTE':
        notes.add(unescapeVcardValue(rawValue));
      case 'EMAIL':
        final address = unescapeVcardValue(rawValue).trim();
        if (address.isNotEmpty) {
          final (label, preferred) = parseEmailHeader(header);
          parsedEmails.add((address, label, preferred));
        }
    }
  }
  if (version != '3.0') {
    return (null, 'Only vCard 3.0 is supported');
  }
  if (parsedEmails.isEmpty) {
    return (null, 'Contact has no email address');
  }
  final seen = <String>{};
  parsedEmails.retainWhere((email) => seen.add(email.$1.toLowerCase()));
  var preferredIndex = parsedEmails.indexWhere((email) => email.$3);
  if (preferredIndex < 0) preferredIndex = 0;
  final name = displayName.isEmpty ? structuredName : displayName;
  if (name.runes.length > maxContactDisplayNameChars) {
    return (
      null,
      'Contact display name must not exceed $maxContactDisplayNameChars characters'
    );
  }
  return (
    ContactInput(
      displayName: name,
      notes: notes.join(_lf).trim(),
      emails: [
        for (var i = 0; i < parsedEmails.length; i++)
          ContactEmailInput(
            address: parsedEmails[i].$1,
            label: parsedEmails[i].$2,
            isPrimary: i == preferredIndex,
          ),
      ],
    ),
    null,
  );
}

/// One entry per card: a ContactInput or an error String.
List<Object> parseVcards(String data) {
  if (utf8.encode(data).length > maxVcardBytes) {
    throw MailValidationError('vCard import must not exceed 5 MiB');
  }
  final normalized = data.replaceAll(_crlf, _lf).replaceAll(_cr, _lf);
  final unfolded = <String>[];
  for (final rawLine in normalized.split(_lf)) {
    if (rawLine.startsWith(' ') || rawLine.startsWith(_tab)) {
      if (unfolded.isNotEmpty) {
        unfolded[unfolded.length - 1] = unfolded.last + rawLine.substring(1);
      }
    } else {
      unfolded.add(rawLine);
    }
  }
  final cardCount =
      unfolded.where((line) => line.toLowerCase() == 'begin:vcard').length;
  if (cardCount > maxVcardContacts) {
    throw MailValidationError(
        'vCard import must not contain more than 10,000 contacts');
  }
  final results = <Object>[];
  List<String>? currentLines;
  var nestedDepth = 0;
  String? currentError;
  for (final line in unfolded) {
    if (line.toLowerCase() == 'begin:vcard') {
      if (currentLines != null) {
        nestedDepth++;
        currentError ??= 'Nested BEGIN:VCARD';
      } else {
        currentLines = [];
        nestedDepth = 0;
        currentError = null;
      }
    } else if (line.toLowerCase() == 'end:vcard') {
      if (currentLines != null && nestedDepth > 0) {
        nestedDepth--;
        continue;
      }
      if (currentLines != null) {
        if (currentError != null) {
          results.add(currentError);
        } else {
          final (input, error) = parseVcard(currentLines);
          results.add(error ?? input!);
        }
        currentLines = null;
      }
    } else if (currentLines != null && nestedDepth == 0) {
      currentLines.add(line);
    }
  }
  if (currentLines != null) {
    results.add(currentError ?? 'Missing END:VCARD');
  }
  return results;
}

String foldVcardLine(String line) {
  if (utf8.encode(line).length <= 75) return line + _crlf;
  final output = StringBuffer();
  var remaining = line;
  var first = true;
  while (remaining.isNotEmpty) {
    final limit = first ? 75 : 74;
    var end = remaining.length;
    while (end > 0 && utf8.encode(remaining.substring(0, end)).length > limit) {
      end--;
    }
    if (end == 0) end = 1;
    if (!first) output.write(' ');
    output.write(remaining.substring(0, end));
    output.write(_crlf);
    remaining = remaining.substring(end);
    first = false;
  }
  return output.toString();
}

String serializeContactVcard(ContactRecord contact) {
  final output = StringBuffer();
  for (final line in [
    'BEGIN:VCARD',
    'VERSION:3.0',
    'FN:${escapeVcardValue(contact.displayName)}',
    'N:;;;;',
  ]) {
    output.write(foldVcardLine(line));
  }
  for (final email in contact.emails) {
    final label = switch (email.label) {
      'work' => 'WORK',
      'personal' => 'HOME',
      _ => 'INTERNET',
    };
    final preferred = email.isPrimary ? ',PREF' : '';
    output.write(foldVcardLine(
        'EMAIL;TYPE=$label$preferred:${escapeVcardValue(email.address)}'));
  }
  if (contact.notes.isNotEmpty) {
    output.write(foldVcardLine('NOTE:${escapeVcardValue(contact.notes)}'));
  }
  output.write('END:VCARD' + _crlf);
  return output.toString();
}

class ContactsService {
  ContactsService(this.store);

  final PebbleStoreWriter store;

  VcardImportResult importContactsVcard(String data) {
    final cards = parseVcards(data);
    final result = VcardImportResult();
    // The Rust import runs in one transaction; the Dart store
    // applies each card atomically and validation failures are
    // per-card, matching the observable result.
    for (var index = 0; index < cards.length; index++) {
      final card = cards[index];
      if (card is String) {
        _pushImportError(result, index, card);
        continue;
      }
      var input = card as ContactInput;
      final owners = <String>{};
      for (final email in input.emails) {
        final owner = store.getContactByEmail(email.address);
        if (owner != null) owners.add(owner.id);
      }
      var merged = false;
      if (owners.length > 1) {
        _pushImportError(result, index,
            'Email addresses belong to multiple existing contacts');
        continue;
      }
      if (owners.length == 1) {
        final existing = store.getContact(owners.single);
        if (existing == null) {
          throw StateError('Existing contact could not be loaded');
        }
        final mergedInput = _mergeInput(existing, input);
        if (mergedInput == null) {
          result.skipped++;
          continue;
        }
        input = mergedInput;
        merged = true;
      }
      try {
        store.saveContact(input);
        if (merged) {
          result.merged++;
        } else {
          result.created++;
        }
      } on MailValidationError catch (error) {
        _pushImportError(result, index, error.message);
      }
    }
    return result;
  }

  String exportContactsVcard() {
    final contacts = <ContactRecord>[];
    var offset = 0;
    while (true) {
      final page = store.listContacts(limit: 200, offset: offset);
      contacts.addAll(page);
      if (page.length < 200) break;
      offset += page.length;
    }
    contacts.sort((a, b) {
      final byName =
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
      return byName != 0 ? byName : a.createdAt.compareTo(b.createdAt);
    });
    return [
      for (final contact in contacts) serializeContactVcard(contact),
    ].join();
  }

  ContactRecord contactForEditing(String id) {
    return store.getContact(id) ??
        (throw MailValidationError('The contact is no longer available'));
  }

  ContactRecord saveContact(ContactRecord? expected, ContactInput input) {
    if (input.emails.length > 100) {
      throw MailValidationError(
          'A contact cannot have more than 100 email addresses');
    }
    return store.saveContactIfCurrent(expected, input);
  }

  void deleteContact(ContactRecord expected, bool suppressAddresses) {
    store.deleteContactIfCurrent(expected,
        suppressAddresses: suppressAddresses);
  }

  ContactRecord setContactFavorite(ContactRecord expected, bool isFavorite) {
    store.setContactFavoriteIfCurrent(expected, isFavorite);
    return store.getContact(expected.id) ??
        (throw MailValidationError('The contact is no longer available'));
  }

  List<ContactSuggestion> searchContactSuggestions(
    String accountId,
    String query,
  ) {
    if (query.runes.length > 512 || store.getFullAccount(accountId) == null) {
      throw MailValidationError('The recipient search is invalid');
    }
    return store.searchContactSuggestions(accountId, query, 20);
  }

  void suppressContactSuggestion(String accountId, String address) {
    if (store.getFullAccount(accountId) == null) {
      throw MailValidationError('The sending account is no longer available');
    }
    store.suppressContactSuggestion(address);
  }

  void _pushImportError(VcardImportResult result, int index, String message) {
    result.invalid++;
    if (result.errors.length < maxImportErrors) {
      result.errors.add('Card ${index + 1}: $message');
    }
  }

  ContactInput? _mergeInput(ContactRecord existing, ContactInput imported) {
    final emails = [
      for (final email in existing.emails)
        ContactEmailInput(
          id: email.id,
          address: email.address,
          label: email.label,
          isPrimary: email.isPrimary,
        ),
    ];
    final known = {
      for (final email in emails) email.address.toLowerCase(),
    };
    for (final email in imported.emails) {
      if (known.add(email.address.toLowerCase())) {
        emails.add(ContactEmailInput(
          id: email.id,
          address: email.address,
          label: email.label,
          isPrimary: false,
        ));
      }
    }
    final displayName = existing.displayName.trim().isEmpty
        ? imported.displayName
        : existing.displayName;
    final notes =
        existing.notes.trim().isEmpty ? imported.notes : existing.notes;
    if (emails.length == existing.emails.length &&
        displayName == existing.displayName &&
        notes == existing.notes) {
      return null;
    }
    return ContactInput(
      id: existing.id,
      displayName: displayName,
      notes: notes,
      isFavorite: existing.isFavorite,
      emails: emails,
    );
  }
}
