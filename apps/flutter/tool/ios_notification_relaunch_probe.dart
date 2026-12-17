// Test-only entrypoint, not referenced by the production app. It refuses
// physical devices, other simulator IDs and profiles containing mail data.
import 'dart:io';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pebble/mail_actions.dart';
import 'package:pebble/profile_accounts.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/sync_mode_preferences.dart';
Future<void> main()async{
  WidgetsFlutterBinding.ensureInitialized();
  final id=const String.fromEnvironment('PEBBLE_DISPOSABLE_SIMULATOR');
  final home=Directory.systemTemp.parent.path;
  if(!Platform.isIOS || !RegExp(r'^[A-F0-9-]{36}$').hasMatch(id) || !home.contains('/CoreSimulator/Devices/$id/'))return;
  final marker=File('$home/Documents/notify-relaunch-fixture.txt');
  final phase=await marker.exists()?await marker.readAsString():'';
  await File('$home/Documents/notify-probe-started').writeAsString('started',flush:true);
  try{
    final directory=await loadProfileDirectory();
    if(!directory.contains('/CoreSimulator/Devices/$id/') || await Directory('$directory/db').exists())throw StateError('not disposable/empty');
    await Directory(directory).create(recursive:true);
    final prefs=SyncModePreferences();
    String result;
    if(phase.isEmpty){
      await prefs.saveNotificationsEnabled(directory,true);
      result='1:seeded on';
    }else {
      final expected=phase=='1:seeded on';
      final controller=ProfileMailActions(modePreferences:prefs);
      final granted=await controller.authorize(restoreOnly:true,autoStartSync:true);
      final correct=!granted && !controller.authorized && !controller.notificationsEnabled && controller.notificationPreferenceEnabled==expected;
      controller.dispose();if(!correct)throw StateError('choice or lock diverged');
      if(expected)await prefs.saveNotificationsEnabled(directory,false);
      result=expected?'2:cold on; writer locked; seeded off':'3:cold off; writer locked';
    }
    await marker.writeAsString(result,flush:true);
    runApp(CupertinoApp(home:Center(child:Text(result))));
  }catch(e){await marker.writeAsString('FAILED:${e.runtimeType}',flush:true);}
}
