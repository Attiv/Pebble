# Keep Pebble native JNI push bridge & FCM service intact under R8 release builds
-keep class com.vitta.pebble.PebblePushBridge { *; }
-keep class com.vitta.pebble.PebbleFirebaseMessagingService { *; }
-keep class com.vitta.pebble.PebbleKeystore { *; }
-keep class com.google.firebase.messaging.** { *; }
