import 'package:flutter/services.dart';

const defaultMailSettingsChannel = MethodChannel(
  'com.vitta.pebble/mail-settings',
);

Future<void> openDefaultMailSettings() async {
  await defaultMailSettingsChannel.invokeMethod<void>(
    'openDefaultMailSettings',
  );
}
