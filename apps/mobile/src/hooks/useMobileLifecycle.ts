import { useEffect } from "react";
import { listen } from "@tauri-apps/api/event";
import { useQueryClient } from "@tanstack/react-query";
import {
  mobileAppLifecycle,
  registerPushDevice,
  requestMobilePushPermission,
  submitMobileOAuthCallback,
} from "@pebble/shared/api";
import { useComposeStore, useMailStore, useUIStore } from "@pebble/shared/stores";

let didRequestInitialPushPermission = false;

interface NotificationOpenPayload {
  account_id?: string;
  message_id?: string;
}

interface PushTokenPayload {
  platform: "ios" | "android";
  push_token: string;
  bundle_id?: string;
}

/**
 * Bridges native iOS/Android lifecycle, APNs/FCM push token updates, tap-to-open
 * notification routing, and hardware back presses to the shared Tauri backend.
 */
export function useMobileLifecycle(onHardwareBack: () => boolean) {
  const queryClient = useQueryClient();

  // Trigger native iOS/Android notification permission prompt once on startup.
  // If already granted, iOS silently calls registerForRemoteNotifications() to refresh APNs token.
  useEffect(() => {
    if (didRequestInitialPushPermission) return;
    didRequestInitialPushPermission = true;
    void requestMobilePushPermission().catch(() => {});
  }, []);

  useEffect(() => {
    const onVisibility = () => {
      const next = document.visibilityState === "visible" ? "foreground" : "background";
      void mobileAppLifecycle(next).catch(() => {});
      if (next === "foreground") {
        void queryClient.invalidateQueries({ queryKey: ["messages"] });
        void queryClient.invalidateQueries({ queryKey: ["account-unread-counts"] });
        void queryClient.invalidateQueries({ queryKey: ["folder-unread-counts"] });
      }
    };

    document.addEventListener("visibilitychange", onVisibility);
    return () => document.removeEventListener("visibilitychange", onVisibility);
  }, [queryClient]);

  useEffect(() => {
    const unlisteners: Array<Promise<() => void>> = [];

    // Push notification tap -> jump directly to the synced message
    unlisteners.push(
      listen<NotificationOpenPayload>("mail:notification-open", (event) => {
        const msgId = event.payload?.message_id;
        if (!msgId) return;
        useUIStore.getState().openMessageInInbox(msgId);
        void queryClient.invalidateQueries({ queryKey: ["messages"] });
      }),
    );

    // Native iOS AppDelegate / Android FirebaseMessagingService emits token
    unlisteners.push(
      listen<PushTokenPayload>("mobile:push-token", (event) => {
        const { platform, push_token, bundle_id } = event.payload ?? {};
        if (!platform || !push_token) return;
        void registerPushDevice(platform, push_token, bundle_id).catch(() => {});
      }),
    );

    // Native OAuth ASWebAuthenticationSession / Custom Tabs redirect callback
    unlisteners.push(
      listen<string>("mobile:oauth-callback", (event) => {
        if (typeof event.payload === "string" && event.payload.length > 0) {
          void submitMobileOAuthCallback(event.payload).catch(() => {});
        }
      }),
    );

    // New mail arrival refresh
    unlisteners.push(
      listen("mail:new", () => {
        void queryClient.invalidateQueries({ queryKey: ["messages"] });
        void queryClient.invalidateQueries({ queryKey: ["threads"] });
        void queryClient.invalidateQueries({ queryKey: ["account-unread-counts"] });
        void queryClient.invalidateQueries({ queryKey: ["folder-unread-counts"] });
      }),
    );

    // External mailto: deep link -> open compose sheet
    unlisteners.push(
      listen<{ urls: string[] }>("app:open-mailto", (event) => {
        const raw = event.payload?.urls?.[0];
        if (!raw) return;
        const addr = raw.replace(/^mailto:/i, "").split("?")[0]?.trim();
        useComposeStore.getState().openCompose("new", null, addr ? { to: [addr] } : null);
      }),
    );

    // Native Android back button event emitted by MainActivity
    unlisteners.push(
      listen("mobile:back-button", () => {
        onHardwareBack();
      }),
    );

    // Also allow window global hook for iOS/Android native WebView evaluateJavaScript bridges
    const w = window as unknown as {
      __pebbleReceivePushToken?: (platform: "ios" | "android", token: string, bundleId?: string) => void;
      __pebbleOpenMessage?: (messageId: string) => void;
      __pebbleReceiveOAuthCallback?: (url: string) => void;
      __pebbleHandleBack?: () => boolean;
    };
    w.__pebbleReceivePushToken = (platform, token, bundleId) => {
      void registerPushDevice(platform, token, bundleId).catch(() => {});
    };
    w.__pebbleOpenMessage = (messageId) => {
      useMailStore.getState().setSelectedMessage(messageId);
      useUIStore.getState().setActiveView("inbox");
    };
    w.__pebbleReceiveOAuthCallback = (url) => {
      void submitMobileOAuthCallback(url).catch(() => {});
    };
    w.__pebbleHandleBack = onHardwareBack;

    return () => {
      for (const p of unlisteners) {
        void p.then((fn) => fn()).catch(() => {});
      }
      delete w.__pebbleReceivePushToken;
      delete w.__pebbleOpenMessage;
      delete w.__pebbleReceiveOAuthCallback;
      delete w.__pebbleHandleBack;
    };
  }, [onHardwareBack, queryClient]);
}
