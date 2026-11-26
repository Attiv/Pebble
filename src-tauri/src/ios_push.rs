//! iOS remote notification (APNs) delegate hooks and registration bridge.
//!
//! `tauri-plugin-notification` handles `UNUserNotificationCenter` permission
//! prompts (`request_permission` / `permission_state`), but does not invoke
//! `UIApplication.shared.registerForRemoteNotifications()` or implement
//! `AppDelegate`'s APNs token callbacks. This module attaches those Objective-C
//! callbacks onto `tao`'s runtime `AppDelegate` class via `objc2` so both
//! `staticlib` and `cdylib` targets link without extra Xcode symbols.

use objc2::ffi::class_addMethod;
use objc2::runtime::{AnyClass, AnyObject, Bool, Imp, Sel};
use objc2::{msg_send, sel};
use std::ffi::{c_char, CStr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use tauri::AppHandle;
use tracing::{info, warn};

const IOS_BUNDLE_ID: &str = "com.vitta.pebble";

static APP_HANDLE: OnceLock<AppHandle> = OnceLock::new();
static DELEGATE_INSTALLED: AtomicBool = AtomicBool::new(false);

/// Attaches APNs registration callbacks to `tao`'s runtime `AppDelegate` class.
///
/// Safe to call multiple times; once installed, subsequent calls are no-ops.
pub fn install_ios_push_delegate(app: &AppHandle) {
    let _ = APP_HANDLE.set(app.clone());
    if DELEGATE_INSTALLED.load(Ordering::Acquire) {
        return;
    }

    let Some(cls) = AnyClass::get(c"AppDelegate") else {
        warn!("Objective-C class `AppDelegate` is not registered yet; deferring APNs delegate install");
        return;
    };

    unsafe {
        let cls_ptr = cls as *const AnyClass as *mut AnyClass;
        let types = c"v@:@@".as_ptr();

        let did_register_imp: Imp = std::mem::transmute::<
            unsafe extern "C-unwind" fn(*mut AnyObject, Sel, *mut AnyObject, *mut AnyObject),
            Imp,
        >(did_register_for_remote_notifications);
        let added_register: Bool = class_addMethod(
            cls_ptr,
            sel!(application:didRegisterForRemoteNotificationsWithDeviceToken:),
            did_register_imp,
            types,
        );

        let did_fail_imp: Imp = std::mem::transmute::<
            unsafe extern "C-unwind" fn(*mut AnyObject, Sel, *mut AnyObject, *mut AnyObject),
            Imp,
        >(did_fail_to_register_for_remote_notifications);
        let added_fail: Bool = class_addMethod(
            cls_ptr,
            sel!(application:didFailToRegisterForRemoteNotificationsWithError:),
            did_fail_imp,
            types,
        );

        DELEGATE_INSTALLED.store(true, Ordering::Release);
        info!(
            "Installed iOS APNs AppDelegate callbacks (didRegister={}, didFail={})",
            added_register.as_bool(),
            added_fail.as_bool()
        );
    }
}

/// Calls `[[UIApplication sharedApplication] registerForRemoteNotifications]` on the main thread.
pub fn register_ios_remote_notifications(app: &AppHandle) {
    install_ios_push_delegate(app);

    if let Err(err) = app.run_on_main_thread(|| unsafe {
        let Some(ui_app_cls) = AnyClass::get(c"UIApplication") else {
            warn!("Objective-C class `UIApplication` not found");
            return;
        };
        let shared: *mut AnyObject = msg_send![ui_app_cls, sharedApplication];
        if shared.is_null() {
            warn!("UIApplication.sharedApplication returned null; skipping APNs registration");
            return;
        }
        let _: () = msg_send![shared, registerForRemoteNotifications];
        info!("Requested iOS APNs remote notification registration");
    }) {
        warn!("Failed to schedule iOS remote notification registration on main thread: {err}");
    }
}

unsafe extern "C-unwind" fn did_register_for_remote_notifications(
    _this: *mut AnyObject,
    _cmd: Sel,
    _application: *mut AnyObject,
    device_token: *mut AnyObject,
) {
    if device_token.is_null() {
        return;
    }

    let len: usize = msg_send![device_token, length];
    let bytes_ptr: *const u8 = msg_send![device_token, bytes];
    if len == 0 || bytes_ptr.is_null() {
        warn!("Received empty iOS APNs device token");
        return;
    }

    let slice = std::slice::from_raw_parts(bytes_ptr, len);
    let mut token_hex = String::with_capacity(len * 2);
    for byte in slice {
        use std::fmt::Write as _;
        let _ = write!(&mut token_hex, "{byte:02x}");
    }

    info!("Received iOS APNs device token ({len} bytes)");

    if let Some(app) = APP_HANDLE.get().cloned() {
        tauri::async_runtime::spawn(async move {
            crate::commands::push::handle_native_push_token(
                app,
                "ios",
                token_hex,
                Some(IOS_BUNDLE_ID.to_string()),
            )
            .await;
        });
    }
}

unsafe extern "C-unwind" fn did_fail_to_register_for_remote_notifications(
    _this: *mut AnyObject,
    _cmd: Sel,
    _application: *mut AnyObject,
    error: *mut AnyObject,
) {
    if error.is_null() {
        warn!("iOS APNs remote notification registration failed with unknown error");
        return;
    }

    let desc_obj: *mut AnyObject = msg_send![error, localizedDescription];
    if !desc_obj.is_null() {
        let utf8: *const c_char = msg_send![desc_obj, UTF8String];
        if !utf8.is_null() {
            let message = CStr::from_ptr(utf8).to_string_lossy();
            warn!("iOS APNs remote notification registration failed: {message}");
            return;
        }
    }

    warn!("iOS APNs remote notification registration failed");
}
