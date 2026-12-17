import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/oauth_browser.dart';
import 'package:pebble/rust_api.dart';

import 'mail_actions_test.dart' show FakeWritableProfile;

class FakeOAuthTicket extends Fake implements OAuthSignInTicket {
  int cancellations = 0;
  @override
  Future<void> cancel() async {
    cancellations++;
  }
}

class FakeOAuthLaunch extends Fake implements OAuthSignInLaunch {
  FakeOAuthLaunch({
    this.authorizationUrl =
        'https://accounts.google.com/o/oauth2/v2/auth?state=fixture',
    this.redirectUri = 'com.vitta.pebble://oauth/callback',
    OAuthSignInTicket? ticket,
  }) : ticket = ticket ?? FakeOAuthTicket();
  @override
  final String authorizationUrl;
  @override
  final String redirectUri;
  @override
  final OAuthSignInTicket ticket;
}

class FakeOAuthBrowser extends OAuthBrowser {
  Completer<String?>? pending;
  final requests = <String>[];
  final cancellations = <String>[];
  @override
  Future<String?> authorize(OAuthSignInLaunch launch, String requestId) async {
    requests.add(requestId);
    return pending == null
        ? 'com.vitta.pebble://oauth/callback?code=fixture&state=fixture'
        : await pending!.future;
  }

  @override
  Future<void> cancel(String requestId) async {
    cancellations.add(requestId);
  }
}

class OAuthWriter extends FakeWritableProfile {
  final ticket = FakeOAuthTicket();
  var starts = 0;
  var finishes = 0;
  String? callback;
  @override
  Future<OAuthSignInLaunch> beginOauthSignIn({
    required OAuthProvider provider,
    required String displayName,
    String? accountLabel,
    required AccountProxyPolicy proxyPolicy,
    String? proxyHost,
    int? proxyPort,
  }) async {
    starts++;
    return FakeOAuthLaunch(ticket: ticket);
  }

  @override
  Future<AccountSummary> finishOauthSignIn({
    String? reconnectAccountId,
    required OAuthSignInTicket ticket,
    String? callbackUrl,
  }) async {
    expect(identical(ticket, this.ticket), isTrue);
    finishes++;
    callback = callbackUrl;
    return const AccountSummary(
      id: 'verified',
      email: 'verified@example.invalid',
      displayName: 'Verified',
      provider: 'gmail',
    );
  }
}

Future<AccountSummary> addOAuthFixture(
  ProfileMailActions actions, {
  bool Function()? current,
}) => actions.signInOAuth(
  directory: '/fixture',
  provider: OAuthProvider.gmail,
  displayName: 'Sender',
  accountLabel: 'Work',
  proxyPolicy: AccountProxyPolicy.inherit,
  isCurrent: current ?? () => true,
);

void main() {
  const channel = MethodChannel('pebble/test-oauth-profile');
  const browserChannel = MethodChannel('pebble/test-oauth-browser');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'authorizeProfileEditing' ? true : null,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(browserChannel, null);
  });

  testWidgets(
    'native browser exchanges only the exact registered route and request identity',
    (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(browserChannel, (call) async {
            calls.add(call);
            return call.method == 'authorize'
                ? 'com.vitta.pebble://oauth/callback?code=one&state=fixture'
                : null;
          });
      const browser = OAuthBrowser(channel: browserChannel, mobile: true);
      final callback = await browser.authorize(FakeOAuthLaunch(), 'request-1');
      expect(callback, contains('code=one'));
      expect(calls.single.arguments, containsPair('requestId', 'request-1'));
      expect(
        calls.single.arguments,
        containsPair('redirectUri', 'com.vitta.pebble://oauth/callback'),
      );
      await browser.cancel('request-1');
      expect(calls.last.method, 'cancel');
      expect(calls.last.arguments, {'requestId': 'request-1'});
    },
  );

  testWidgets(
    'untrusted authorization URLs and unregistered callbacks never open a browser',
    (tester) async {
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(browserChannel, (call) async {
            calls++;
            return null;
          });
      const browser = OAuthBrowser(channel: browserChannel, mobile: true);
      for (final launch in [
        FakeOAuthLaunch(authorizationUrl: 'https://attacker.invalid/authorize'),
        FakeOAuthLaunch(
          authorizationUrl: 'https://user@accounts.google.com/authorize',
        ),
        FakeOAuthLaunch(redirectUri: 'other://oauth/callback'),
      ]) {
        await expectLater(
          browser.authorize(launch, 'request'),
          throwsStateError,
        );
      }
      expect(calls, 0);
    },
  );

  testWidgets(
    'sign-in requires the original authorized profile and refreshes on success',
    (tester) async {
      final writer = OAuthWriter();
      final browser = FakeOAuthBrowser();
      final actions = ProfileMailActions(
        channel: channel,
        oauthBrowser: browser,
        loadDirectory: () async => '/fixture',
        openProfile: ({required profileDir}) async => writer,
      );
      await expectLater(addOAuthFixture(actions), throwsStateError);
      expect(writer.starts, 0);
      await actions.authorize(expectedDirectory: '/fixture');
      await tester.pump();
      var changed = 0;
      actions.addListener(() => changed++);
      expect(
        (await addOAuthFixture(actions)).email,
        'verified@example.invalid',
      );
      expect(writer.starts, 1);
      expect(writer.finishes, 1);
      expect(writer.callback, contains('state=fixture'));
      expect(writer.ticket.cancellations, 1);
      expect(changed, greaterThan(0));
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'revocation cancels the ticket and retains the writer until the browser finishes',
    (tester) async {
      final writer = OAuthWriter();
      final browser = FakeOAuthBrowser()..pending = Completer<String?>();
      final actions = ProfileMailActions(
        channel: channel,
        oauthBrowser: browser,
        loadDirectory: () async => '/fixture',
        openProfile: ({required profileDir}) async => writer,
      );
      await actions.authorize(expectedDirectory: '/fixture');
      final pending = expectLater(addOAuthFixture(actions), throwsStateError);
      await tester.pump();
      expect(browser.requests, hasLength(1));
      await expectLater(addOAuthFixture(actions), throwsStateError);
      actions.close();
      await tester.pump();
      expect(writer.ticket.cancellations, greaterThan(0));
      expect(writer.disposals, 0);
      browser.pending!.complete(
        'com.vitta.pebble://oauth/callback?code=late&state=fixture',
      );
      await pending;
      await tester.pump();
      expect(writer.finishes, 0);
      expect(writer.disposals, 1);
      actions.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'profile changes during browser authorization never submit the callback',
    (tester) async {
      var directory = '/fixture';
      final writer = OAuthWriter();
      final browser = FakeOAuthBrowser()..pending = Completer<String?>();
      final actions = ProfileMailActions(
        channel: channel,
        oauthBrowser: browser,
        loadDirectory: () async => directory,
        openProfile: ({required profileDir}) async => writer,
      );
      await actions.authorize(expectedDirectory: '/fixture');
      final pending = expectLater(addOAuthFixture(actions), throwsStateError);
      await tester.pump();
      directory = '/other';
      browser.pending!.complete(
        'com.vitta.pebble://oauth/callback?code=late&state=fixture',
      );
      await pending;
      expect(writer.finishes, 0);
      expect(actions.authorized, isFalse);
      expect(writer.ticket.cancellations, greaterThan(0));
      actions.dispose();
      await tester.pump();
    },
  );
}
