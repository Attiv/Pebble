# 证书与 Firebase 补齐指南（iOS App Store + Android FCM）

代码、跨端架构、`crates/pebble-nse`、`apps/mobile`、`apps/push-server` 与原生桥接模板均已就绪。拿到苹果开发者证书与 Firebase 文件后，只需完成下面 4 步即可出包联调与提审：

## 1. 初始化 Tauri 移动端原生工程与交叉编译目标

```bash
# 安装 Rust 移动端编译目标
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-linux-android armv7-linux-androideabi

# 生成 Xcode 与 Gradle 工程骨架（自动读取 tauri.ios.conf.json / tauri.android.conf.json）
pnpm tauri ios init
pnpm tauri android init
```

## 2. 补齐 iOS（App Store + APNs）

1. 在 Apple Developer Portal 注册两个 App ID，均开启 **Push Notifications**、**App Groups (`group.com.vitta.pebble`)**、**Keychain Sharing (`$(AppIdentifierPrefix)com.vitta.pebble.shared`)**：
   - 主 App：`com.vitta.pebble`
   - 通知扩展：`com.vitta.pebble.NotificationService`
2. 在 Apple Developer → Keys 创建 1 个开启 APNs 的 Auth Key，下载 `.p8` 文件并记下 `Key ID` 与 `Team ID`。
3. 在 Xcode 打开 `src-tauri/gen/apple/pebble.xcodeproj`：
   - 选好你的 Development Team，将 `src-tauri/mobile-native/ios/` 下的 `PebbleKeychainGroup.swift`、`PebbleOAuthSession.swift`、`PrivacyInfo.xcprivacy`、`Pebble.entitlements` 和 `en.lproj`/`zh-Hans.lproj/Localizable.strings` 加入主 Target，在启动时调用 `PebbleMobileShared.configureEnvironmentForTauri()`。
   - 新建 **Notification Service Extension** Target（Bundle ID `com.vitta.pebble.NotificationService`），合入 `PebbleNotificationService/NotificationService.swift`、`PebbleNotificationService.entitlements` 与 `PebbleKeychainGroup.swift`，并链接 `crates/pebble-nse` 编译出的 `libpebble_nse.a`（Bridging Header 引入 `crates/pebble-nse/include/pebble_nse.h`）。
   - 在 `Info.plist` 添加 `ITSAppUsesNonExemptEncryption = NO`（仅使用标准 TLS/本地存储加密，免出口人工审核）。
4. 运行 `pnpm build:ios` 打出 `.ipa` 并上传 App Store Connect。

## 3. 补齐 Android（仅 FCM）

1. 在 Firebase Console 新建 Android 应用（包名 `com.vitta.pebble`），下载 `google-services.json` 放到 `src-tauri/gen/android/app/google-services.json`。
2. 在 `src-tauri/gen/android/build.gradle.kts` 添加 Google Services 插件，在 `app/build.gradle.kts` 仅引入 `com.google.firebase:firebase-messaging-ktx`，并合并 `src-tauri/mobile-native/android/proguard-rules.pro`。
3. 将 `src-tauri/mobile-native/android/PebbleKeystore.kt` 与 `PebbleFirebaseMessagingService.kt` 放入 `src-tauri/gen/android/app/src/main/java/com/vitta/pebble/`：
   - 在 `Application.onCreate()` 调 `PebbleKeystore.configureEnvironmentForTauri(this)` 与 `PebbleFirebaseMessagingService.ensureChannels(this)`。
   - 在 `AndroidManifest.xml` 注册 `PebbleFirebaseMessagingService` 与 Android 13+ `POST_NOTIFICATIONS` 权限。
4. 运行 `pnpm build:android` 产出 `.apk` / `.aab`。

## 4. 部署 `apps/push-server`

```bash
cd apps/push-server
cp .env.example .env
# 在 .env 中填入 PUSH_MASTER_KEY、APNS_KEY_ID、APNS_TEAM_ID、APNS_KEY_P8_PATH 与 FCM_SERVICE_ACCOUNT_PATH
# 将 .p8 与 Firebase Service Account JSON 放到 ./secrets/ 目录后启动：
docker compose up -d --build
```
