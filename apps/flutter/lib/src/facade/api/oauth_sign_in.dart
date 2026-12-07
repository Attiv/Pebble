// Dart-core facade: same surface as the former flutter_rust_bridge
// generated API, implemented over lib/src/core. DTO shapes are carried
// over unchanged so the UI layer compiles and behaves identically.
import 'dart:async';

import '../platform_types.dart';
// Rust type: RustOpaqueMoi<flutter_rust_bridge::for_generated::RustAutoOpaqueInner<OAuthSignInTicket>>
class OAuthSignInTicket {
  OAuthSignInTicket({this.onCancel});

  final Future<void> Function()? onCancel;

  Future<void> cancel() => onCancel?.call() ?? Future<void>.value();
}

enum OAuthProvider { gmail, outlook }

class OAuthSignInLaunch {
  final String authorizationUrl;
  final String redirectUri;
  final OAuthSignInTicket ticket;

  const OAuthSignInLaunch({
    required this.authorizationUrl,
    required this.redirectUri,
    required this.ticket,
  });

  @override
  int get hashCode =>
      authorizationUrl.hashCode ^ redirectUri.hashCode ^ ticket.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OAuthSignInLaunch &&
          runtimeType == other.runtimeType &&
          authorizationUrl == other.authorizationUrl &&
          redirectUri == other.redirectUri &&
          ticket == other.ticket;
}
