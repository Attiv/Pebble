import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

class FakeWebViewPlatform extends WebViewPlatform {
  final controllers = <FakeWebViewController>[];
  var failConfiguration = false;
  Completer<void>? pendingConfiguration;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    final controller = FakeWebViewController(params, failConfiguration);
    controller.pendingConfiguration = pendingConfiguration;
    controllers.add(controller);
    return controller;
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => FakeNavigationDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _View(params);
}

class FakeWebViewController extends PlatformWebViewController {
  FakeWebViewController(super.params, this.failConfiguration)
    : super.implementation();

  final bool failConfiguration;
  Completer<void>? pendingConfiguration;
  final calls = <String>[];
  Object? javaScriptResult;
  late FakeNavigationDelegate delegate;
  late void Function(PlatformWebViewPermissionRequest) permission;
  String? document;

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {
    calls.add('javascript:${javaScriptMode.name}');
    if (failConfiguration) throw StateError('private/native/path');
    await pendingConfiguration?.future;
  }

  @override
  Future<void> setOnPlatformPermissionRequest(
    void Function(PlatformWebViewPermissionRequest) onPermissionRequest,
  ) async {
    calls.add('permissions');
    permission = onPermissionRequest;
  }

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {
    calls.add('delegate');
    delegate = handler as FakeNavigationDelegate;
  }

  final channels = <String, void Function(JavaScriptMessage)>{};

  @override
  Future<void> runJavaScript(String javaScript) async {
    calls.add('runjs');
  }

  @override
  Future<void> addJavaScriptChannel(
    JavaScriptChannelParams javaScriptChannelParams,
  ) async {
    calls.add('channel:${javaScriptChannelParams.name}');
    channels[javaScriptChannelParams.name] =
        javaScriptChannelParams.onMessageReceived;
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    calls.add('runjs');
    return javaScriptResult ?? '';
  }

  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {
    calls.add('load');
    document = html;
    expect(baseUrl, isNull);
    delegate.finished('about:blank');
  }
}

class FakeNavigationDelegate extends PlatformNavigationDelegate {
  FakeNavigationDelegate(super.params) : super.implementation();

  late NavigationRequestCallback navigate;
  late PageEventCallback finished;
  late WebResourceErrorCallback error;

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback callback,
  ) async => navigate = callback;

  @override
  Future<void> setOnPageFinished(PageEventCallback callback) async =>
      finished = callback;

  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback callback) async =>
      error = callback;

  @override
  Future<void> setOnHttpAuthRequest(HttpAuthRequestCallback callback) async {}
}

class _View extends PlatformWebViewWidget {
  _View(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
