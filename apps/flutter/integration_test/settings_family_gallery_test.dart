// Native, offline screenshots of the actual settings route widgets.
import 'dart:io';
import 'dart:ui' as ui;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pebble/account_names_page.dart';
import 'package:pebble/settings_catalog.dart';
import 'package:pebble/about_page.dart';
import 'package:pebble/account_incoming_editor.dart';
import 'package:pebble/account_smtp_editor.dart';
import 'package:pebble/account_proxy_editor.dart';
import 'package:pebble/account_password_editor.dart';
import 'package:pebble/account_xoauth2_editor.dart';
import 'package:pebble/account_sync_folders_editor.dart';
import 'package:pebble/account_color_editor.dart';
import 'package:pebble/account_identity_editor.dart';

import 'package:pebble/background_image_settings_page.dart';
import 'package:pebble/background_image_preferences.dart';
import 'package:pebble/backup_page.dart';
import 'package:pebble/mail_editing_settings.dart';
import 'package:pebble/manual_account_page.dart';
import 'package:pebble/oauth_account_page.dart';
import 'package:pebble/pebble_tokens.dart';
import 'package:pebble/profile_management_page.dart';
import 'package:pebble/push_settings_page.dart';
import 'package:pebble/rule_editor_page.dart';
import 'package:pebble/rust_api.dart';
import 'package:pebble/service_settings_page.dart';
import 'package:pebble/shortcut_settings_page.dart';
import 'package:pebble/shortcut_bindings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../test/backup_page_test.dart' show BackupActions;
import '../test/push_settings_page_test.dart' show FakePushActions;

const acct=AccountSummary(id:'studio',email:'studio@example.invalid',provider:'imap',displayName:'工作室',accountLabel:'示例');
class _A extends BackupActions {
  @override Future<AccountIncomingSettings> getManualIncomingSettings({required String profileDirectory,required String accountId,required bool Function() isCurrent})async=>AccountIncomingSettings(accountId:accountId,host:'imap.example.invalid',port:993,username:'demo',security:DraftConnectionSecurity.tls);
  @override Future<AccountSmtpSettings> getManualSmtpSettings({required String profileDirectory,required String accountId,required bool Function() isCurrent})async=>AccountSmtpSettings(accountId:accountId,host:'smtp.example.invalid',port:465,username:'demo',security:DraftConnectionSecurity.tls);
  @override Future<AccountProxyPreferences> getAccountProxySetting({required String profileDirectory,required String accountId,bool Function()? isCurrent})async=>AccountProxyPreferences(accountId:accountId,policy:AccountProxyPolicy.inherit);
  @override Future<AccountXOAuth2Status> getXoauth2Status({required String profileDirectory,required String accountId,required String expectedEmail,required bool Function() isCurrent})async=>AccountXOAuth2Status(accountId:accountId,imapUsesToken:false,smtpUsesToken:false,hasRefreshToken:false,hasClientSecret:false);
  @override Future<AccountSyncFolders> getImapSyncFolders({required String profileDirectory,required String accountId,required String expectedEmail,required bool Function() isCurrent})async=>AccountSyncFolders(accountId:accountId,folders:const[ImapSyncFolder(remoteId:'INBOX',name:'收件箱',isInbox:true)],selectedRemoteIds:['INBOX'],unreadCount:0);
  @override Future<IntelligenceSettings> intelligenceSettings({required String directory,required bool Function() isCurrent}) async=>const IntelligenceSettings(ai:null,translate:null);
  @override Future<ProfileSettings> profileSettings({required String directory,required bool Function() isCurrent}) async=>const ProfileSettings(rules:[],trustedSenders:[],pending:[],pendingCount:0,inProgressCount:0,failedCount:0);
}
class _Push extends FakePushActions {
  @override bool get authorized=>true;
  @override bool get pushRegistrationSupported=>true;
  @override Future<bool> authorize({String? expectedDirectory,bool restoreOnly=false,bool autoStartSync=false})async=>true;
  @override Future<PushSettings> pushSettings({required String directory,required bool Function() isCurrent})async=>value;
}
class _Prefs extends Fake implements SharedPreferencesAsync {
  @override Future<String?> getString(String key) async=>null;
  @override Future<bool?> getBool(String key) async=>null;
  @override Future<int?> getInt(String key) async=>null;
  @override Future<double?> getDouble(String key) async=>null;
}
void main(){
 IntegrationTestWidgetsFlutterBinding.ensureInitialized();
 testWidgets('synthetic settings route family on actual host', (t) async{
  final out=await Directory.systemTemp.createTemp('pebble-family-gallery-');
  print('SETTINGS_FAMILY=${out.path}');
  final b=GlobalKey(), a=_A(), push=_Push(), cur=ValueNotifier(true);
  final shortcuts=ShortcutPreferences(namespace:()async=>out.path,storage:_Prefs());
  final bg=BackgroundImagePreferences(profileDirectory:()async=>out.path, storage:_Prefs());
  Future<void> show(String id,Widget w,{bool dark=false})async{
   await t.pumpWidget(RepaintBoundary(key:b,child:CupertinoApp(key:ValueKey(id),debugShowCheckedModeBanner:false,
    theme:CupertinoThemeData(brightness:dark?Brightness.dark:Brightness.light,primaryColor:PebbleColors.accent,scaffoldBackgroundColor:PebbleColors.main,barBackgroundColor:PebbleColors.sidebar),locale:const Locale('zh'),supportedLocales:const [Locale('zh')],localizationsDelegates:GlobalCupertinoLocalizations.delegates,home:w)));
   await t.pumpAndSettle();final r=await (b.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio:Platform.isIOS?2:1.5);
   final data=(await r.toByteData(format:ui.ImageByteFormat.png))!; await File('${out.path}/$id.png').writeAsBytes(data.buffer.asUint8List(data.offsetInBytes,data.lengthInBytes));r.dispose();
  }
  await show('01-settings',MailEditingSettings(actions:a, loadAccounts:()async=>[acct]));
  await show('02-accounts',AccountNamesPage(actions:a,loadDirectory:()async=>'/fixture',loadAccounts:()async=>[acct]));
  await show('03-manual',ManualAccountPage(actions:a,profileDirectory:'/fixture',current:cur,isCurrent:()=>true));
  await show('04-google',OAuthAccountPage(actions:a,profileDirectory:'/fixture',provider:OAuthProvider.gmail,current:cur,isCurrent:()=>true));
  await show('05-push',PushSettingsPage(actions:push));
  await show('06-translation',ServiceSettingsPage(actions:a,ai:false));
  await show('07-assistant',ServiceSettingsPage(actions:a,ai:true),dark:true);
  await show('08-privacy',ProfileManagementPage(actions:a,loadAccounts:({required profileDir})async=>[acct]));
  await show('09-rule',RuleEditorPage(actions:a,directory:'/fixture',isCurrent:()=>true));
  await show('10-shortcuts',ShortcutSettingsPage(preferences:shortcuts));
  await show('11-background',BackgroundImageSettingsPage(preferences:bg,loadDirectory:()async=>out.path));
  await show('12-backup',BackupPage(actions:a),dark:true);
  for(final x in SettingsChapter.values){
    if(x==SettingsChapter.system && !Platform.isMacOS && !Platform.isWindows)continue;
    await show('13-chapter-${x.name}',MailSettingsControls(chapter:x,actions:a,loadAccounts:()async=>[acct],backgroundImagePreferences:bg, onCommands:(){}));
  }
  await show('14-password',AccountPasswordEditor(email:acct.email,current:cur,isCurrent:()=>true,authorize:()async=>true,save:(_,_)async{}));
  await show('15-color',AccountColorEditor(email:acct.email,initialColor:'#377DC8',current:cur,isCurrent:()=>true,authorize:()async=>true,save:(_)async{}));
  await show('16-incoming',AccountIncomingEditor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('17-smtp',AccountSmtpEditor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('18-proxy',AccountProxyEditor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('19-folders',AccountSyncFoldersEditor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('20-xoauth2',AccountXoauth2Editor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('21-identity',AccountIdentityEditor(account:acct,directory:'/fixture',current:cur,isCurrent:()=>true,actions:a));
  await show('22-microsoft',OAuthAccountPage(actions:a,profileDirectory:'/fixture',provider:OAuthProvider.outlook,current:cur,isCurrent:()=>true));
  await show('23-about',AboutPage(loadVersion:()async=>'1.0.3',checkHealth:()async=>'合成环境',checkUpdate:()async=>const ReleaseUpdate(latestVersion:'1.0.3',releaseUrl:'https://example.invalid',isNewer:false),openRelease:(_)async=>false,loadLog:()async=>const AppLogSnapshot(path:'/fixture/log',content:'无敏感测试内容',truncated:false)));
  await t.pumpWidget(const SizedBox());await t.pumpAndSettle();a.dispose();push.dispose();cur.dispose();shortcuts.dispose();bg.dispose();
 });
}
