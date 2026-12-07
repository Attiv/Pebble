import 'package:integration_test/integration_test.dart';

import '../test/mailbox_sync_test.dart' as sync_cases;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  sync_cases.main();
}
