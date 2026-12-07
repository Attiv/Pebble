import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_lifecycle.dart';

void main() {
  testWidgets('lifecycle simulation delivers every legal intermediate state', (
    tester,
  ) async {
    tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
    final states = <AppLifecycleState>[];
    final listener = AppLifecycleListener(onStateChange: states.add);
    try {
      tester.binding.setTestLifecycleState(AppLifecycleState.paused);
      tester.binding.setTestLifecycleState(AppLifecycleState.resumed);
      expect(states, [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
    } finally {
      listener.dispose();
    }
  });
}
