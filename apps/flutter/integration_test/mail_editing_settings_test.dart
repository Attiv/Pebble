import 'package:integration_test/integration_test.dart';

import '../test/mail_editing_settings_test.dart' as settings_cases;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  settings_cases.main();
}
