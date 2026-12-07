import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.vitta.pebble/mail-notifications');
  testWidgets('native notifications stay off without explicit opt-in', (
    tester,
  ) async {
    expect(await channel.invokeMethod<bool>('setEnabled', false), isFalse);
    expect(
      await channel.invokeMethod<bool>('showNewMail', {
        'count': 3,
        'chinese': false,
      }),
      isFalse,
    );
    expect(await channel.invokeMethod<bool>('setEnabled', 'invalid'), isFalse);
    expect(
      await channel.invokeMethod<bool>('showNewMail', {'count': -1}),
      isFalse,
    );
  });
}
