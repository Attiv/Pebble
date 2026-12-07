// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import '../platform_types.dart';
class ContactAddress {
  final String? id;
  final String address;
  final ContactAddressLabel label;
  final bool isPrimary;

  const ContactAddress({
    this.id,
    required this.address,
    required this.label,
    required this.isPrimary,
  });

  @override
  int get hashCode =>
      id.hashCode ^ address.hashCode ^ label.hashCode ^ isPrimary.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ContactAddress &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          address == other.address &&
          label == other.label &&
          isPrimary == other.isPrimary;
}

enum ContactAddressLabel { work, personal, other }

class ContactImportResult {
  final int created;
  final int merged;
  final int skipped;
  final int invalid;
  final List<String> errors;

  const ContactImportResult({
    required this.created,
    required this.merged,
    required this.skipped,
    required this.invalid,
    required this.errors,
  });

  @override
  int get hashCode =>
      created.hashCode ^
      merged.hashCode ^
      skipped.hashCode ^
      invalid.hashCode ^
      errors.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ContactImportResult &&
          runtimeType == other.runtimeType &&
          created == other.created &&
          merged == other.merged &&
          skipped == other.skipped &&
          invalid == other.invalid &&
          errors == other.errors;
}

class ContactSaveRequest {
  final ContactSnapshot? expected;
  final String displayName;
  final String notes;
  final bool isFavorite;
  final List<ContactAddress> emails;

  const ContactSaveRequest({
    this.expected,
    required this.displayName,
    required this.notes,
    required this.isFavorite,
    required this.emails,
  });

  @override
  int get hashCode =>
      expected.hashCode ^
      displayName.hashCode ^
      notes.hashCode ^
      isFavorite.hashCode ^
      emails.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ContactSaveRequest &&
          runtimeType == other.runtimeType &&
          expected == other.expected &&
          displayName == other.displayName &&
          notes == other.notes &&
          isFavorite == other.isFavorite &&
          emails == other.emails;
}

class ContactSnapshot {
  final String id;
  final String displayName;
  final String notes;
  final bool isFavorite;
  final List<ContactAddress> emails;
  final PlatformInt64 createdAt;
  final PlatformInt64 updatedAt;

  const ContactSnapshot({
    required this.id,
    required this.displayName,
    required this.notes,
    required this.isFavorite,
    required this.emails,
    required this.createdAt,
    required this.updatedAt,
  });

  @override
  int get hashCode =>
      id.hashCode ^
      displayName.hashCode ^
      notes.hashCode ^
      isFavorite.hashCode ^
      emails.hashCode ^
      createdAt.hashCode ^
      updatedAt.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ContactSnapshot &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          displayName == other.displayName &&
          notes == other.notes &&
          isFavorite == other.isFavorite &&
          emails == other.emails &&
          createdAt == other.createdAt &&
          updatedAt == other.updatedAt;
}

class RecipientSuggestion {
  final String? name;
  final String address;
  final bool isSaved;
  final bool isFavorite;

  const RecipientSuggestion({
    this.name,
    required this.address,
    required this.isSaved,
    required this.isFavorite,
  });

  @override
  int get hashCode =>
      name.hashCode ^ address.hashCode ^ isSaved.hashCode ^ isFavorite.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RecipientSuggestion &&
          runtimeType == other.runtimeType &&
          name == other.name &&
          address == other.address &&
          isSaved == other.isSaved &&
          isFavorite == other.isFavorite;
}
