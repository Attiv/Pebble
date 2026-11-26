import { useCallback, useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import { Bell, BellOff, RefreshCw, ShieldAlert } from "lucide-react";
import {
  getMobilePushPermission,
  getPushConfig,
  requestMobilePushPermission,
  savePushSettings,
  syncPushWatches,
  unregisterPushDevice,
} from "@pebble/shared/api";
import type { MobilePushPermissionState, PushConfigView } from "@pebble/shared/api";
import { extractErrorMessage } from "@pebble/shared/lib";
import { useConfirmStore, useToastStore } from "@pebble/shared/stores";

interface Props {
  onStatusChange?: (cfg: PushConfigView) => void;
}

export default function MobilePushSettingsSection({ onStatusChange }: Props) {
  const { t } = useTranslation();
  const addToast = useToastStore((s) => s.addToast);
  const confirm = useConfirmStore((s) => s.confirm);

  const [pushCfg, setPushCfg] = useState<PushConfigView | null>(null);
  const [permission, setPermission] = useState<MobilePushPermissionState | null>(null);
  const [serverUrl, setServerUrl] = useState("https://pebble-push.vitta.eu.org");
  const [pushBusy, setPushBusy] = useState(false);

  const refreshState = useCallback(() => {
    void getPushConfig()
      .then((cfg) => {
        setPushCfg(cfg);
        setServerUrl(cfg.server_url);
        onStatusChange?.(cfg);
      })
      .catch(() => {});
    void getMobilePushPermission()
      .then((state) => setPermission(state))
      .catch(() => {});
  }, [onStatusChange]);

  useEffect(() => {
    refreshState();

    const unlistenPromise = listen<PushConfigView>("mobile:push-config-updated", (event) => {
      if (!event.payload) return;
      setPushCfg(event.payload);
      setServerUrl(event.payload.server_url);
      onStatusChange?.(event.payload);
    });

    const onVisibility = () => {
      if (document.visibilityState === "visible") {
        refreshState();
      }
    };
    document.addEventListener("visibilitychange", onVisibility);

    return () => {
      document.removeEventListener("visibilitychange", onVisibility);
      void unlistenPromise.then((fn) => fn()).catch(() => {});
    };
  }, [onStatusChange, refreshState]);

  const handleRequestPermission = async () => {
    setPushBusy(true);
    try {
      const next = await requestMobilePushPermission();
      setPermission(next);
      if (next === "granted") {
        addToast({
          message: t("settings.pushPermissionGrantedToast", "Notification permission granted"),
          type: "success",
        });
        const latest = await getPushConfig().catch(() => null);
        if (latest) {
          setPushCfg(latest);
          onStatusChange?.(latest);
        }
      } else if (next === "denied") {
        addToast({
          message: t(
            "settings.pushPermissionDeniedHint",
            "Notifications are turned off in system settings. Enable them in Settings → Notifications → Pebble.",
          ),
          type: "error",
        });
      }
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setPushBusy(false);
    }
  };

  const handleSavePush = async (nextEnabled: boolean) => {
    setPushBusy(true);
    try {
      if (nextEnabled) {
        const perm = await requestMobilePushPermission().catch(() => permission);
        if (perm) {
          setPermission(perm);
          if (perm === "denied") {
            addToast({
              message: t(
                "settings.pushPermissionDeniedHint",
                "Notifications are turned off in system settings. Enable them in Settings → Notifications → Pebble.",
              ),
              type: "error",
            });
          }
        }
      }
      const updated = await savePushSettings(nextEnabled, serverUrl);
      setPushCfg(updated);
      onStatusChange?.(updated);
      addToast({ message: t("settings.saved", "Push settings saved"), type: "success" });
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setPushBusy(false);
    }
  };

  const handleSyncWatches = async () => {
    setPushBusy(true);
    try {
      const count = await syncPushWatches();
      addToast({ message: `Synced ${count} mailbox watch(es)`, type: "success" });
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setPushBusy(false);
    }
  };

  // App Store Review Guideline 5.1.1(v): one-tap wipe of cloud push device & watch credentials
  const handleUnregisterPush = async () => {
    const ok = await confirm({
      title: t("settings.pushEraseTitle", "Unregister push & erase cloud data"),
      message: t(
        "settings.pushEraseConfirm",
        "This removes your APNs/FCM token and encrypted mailbox watch credentials from the push relay server. Local emails on this device are kept.",
      ),
      destructive: true,
    });
    if (!ok) return;
    setPushBusy(true);
    try {
      const reset = await unregisterPushDevice();
      setPushCfg(reset);
      onStatusChange?.(reset);
      addToast({ message: t("settings.pushErased", "Push registration erased"), type: "success" });
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setPushBusy(false);
    }
  };

  const permissionBadge =
    permission === "granted"
      ? {
          text: t("settings.pushPermissionGranted", "Allowed"),
          color: "#15803d",
          bg: "rgba(22, 163, 74, 0.14)",
        }
      : permission === "denied"
        ? {
            text: t("settings.pushPermissionDenied", "Denied"),
            color: "#dc2626",
            bg: "rgba(220, 38, 38, 0.12)",
          }
        : {
            text: t("settings.pushPermissionPrompt", "Not Requested"),
            color: "var(--color-text-secondary)",
            bg: "var(--mobile-card)",
          };

  const statusText = pushCfg?.registered
    ? t("settings.pushStatusConnected", "Connected ({{platform}}) — zero email bodies stored on relay.", {
        platform: pushCfg.platform ?? "mobile",
      })
    : pushCfg?.enabled
      ? t("settings.pushStatusWaitingToken", "Enabled — waiting for system APNs / FCM device token…")
      : t(
          "settings.pushStatusDisabled",
          "Wake-only relay via Apple APNs and Android FCM. Mail is fetched and decrypted locally.",
        );

  return (
    <section
      style={{
        borderRadius: 14,
        border: "1px solid var(--color-border)",
        background: "var(--mobile-card)",
        padding: 16,
        display: "flex",
        flexDirection: "column",
        gap: 14,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12 }}>
        <span style={{ display: "inline-flex", alignItems: "center", gap: 8, fontSize: 15, fontWeight: 700 }}>
          {pushCfg?.enabled ? <Bell size={18} color="var(--color-accent)" /> : <BellOff size={18} />}
          {t("settings.pushNotifications", "Push Notifications (APNs / FCM)")}
        </span>
        <input
          type="checkbox"
          checked={pushCfg?.enabled ?? false}
          disabled={pushBusy}
          onChange={(e) => void handleSavePush(e.target.checked)}
          aria-label="Enable push notifications"
          style={{ width: 22, height: 22 }}
        />
      </div>

      <p style={{ margin: 0, fontSize: 13, color: "var(--color-text-secondary)", lineHeight: 1.5 }}>
        {statusText}
      </p>

      <div
        style={{
          display: "flex",
          flexDirection: "column",
          gap: 8,
          padding: "10px 12px",
          borderRadius: 10,
          border: "1px solid var(--color-border)",
          background: "var(--mobile-surface)",
        }}
      >
        <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8, flexWrap: "wrap" }}>
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <span style={{ fontSize: 13, fontWeight: 600 }}>
              {t("settings.pushPermissionLabel", "System Notification Permission")}
            </span>
            <span
              style={{
                fontSize: 12,
                fontWeight: 600,
                padding: "2px 8px",
                borderRadius: 999,
                color: permissionBadge.color,
                background: permissionBadge.bg,
              }}
            >
              {permissionBadge.text}
            </span>
          </div>
          {permission !== "granted" && (
            <button
              type="button"
              className="mobile-tap"
              disabled={pushBusy}
              onClick={() => void handleRequestPermission()}
              style={{
                padding: "6px 12px",
                borderRadius: 8,
                border: "none",
                background: "var(--color-accent)",
                color: "#fff",
                fontSize: 13,
                fontWeight: 600,
              }}
            >
              {t("settings.pushRequestPermission", "Allow Notifications")}
            </button>
          )}
        </div>
        {permission === "denied" && (
          <p style={{ margin: 0, fontSize: 12, color: "var(--color-text-secondary)", lineHeight: 1.45 }}>
            {t(
              "settings.pushPermissionDeniedHint",
              "Notifications are turned off in system settings. Enable them in Settings → Notifications → Pebble.",
            )}
          </p>
        )}
      </div>

      <label style={{ display: "flex", flexDirection: "column", gap: 6, fontSize: 13 }}>
        <span style={{ color: "var(--color-text-secondary)", fontWeight: 500 }}>Push Relay URL</span>
        <input
          type="url"
          value={serverUrl}
          onChange={(e) => setServerUrl(e.target.value)}
          style={{
            padding: "10px 12px",
            borderRadius: 10,
            border: "1px solid var(--color-border)",
            background: "var(--mobile-surface)",
            color: "var(--color-text-primary)",
            fontSize: 16,
          }}
        />
      </label>

      <div style={{ display: "flex", flexWrap: "wrap", gap: 10 }}>
        <button
          type="button"
          className="mobile-tap"
          disabled={pushBusy}
          onClick={() => void handleSavePush(pushCfg?.enabled ?? true)}
          style={{
            padding: "10px 14px",
            borderRadius: 10,
            border: "1px solid var(--color-border)",
            background: "var(--mobile-surface)",
            color: "var(--color-text-primary)",
            fontSize: 14,
            fontWeight: 600,
          }}
        >
          {t("common.save", "Save URL")}
        </button>
        <button
          type="button"
          className="mobile-tap"
          disabled={pushBusy || !pushCfg?.registered}
          onClick={() => void handleSyncWatches()}
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 6,
            padding: "10px 14px",
            borderRadius: 10,
            border: "1px solid var(--color-border)",
            background: "var(--mobile-surface)",
            color: "var(--color-text-primary)",
            fontSize: 14,
            fontWeight: 600,
            opacity: pushCfg?.registered ? 1 : 0.45,
          }}
        >
          <RefreshCw size={15} />
          Sync Watches
        </button>
      </div>

      <button
        type="button"
        className="mobile-tap"
        disabled={pushBusy}
        onClick={() => void handleUnregisterPush()}
        style={{
          display: "inline-flex",
          alignItems: "center",
          justifyContent: "center",
          gap: 6,
          padding: "11px 14px",
          borderRadius: 10,
          border: "1px solid rgba(220, 38, 38, 0.35)",
          background: "transparent",
          color: "#dc2626",
          fontSize: 13,
          fontWeight: 600,
        }}
      >
        <ShieldAlert size={16} />
        {t("settings.pushEraseButton", "Unregister Push & Delete Cloud Credentials")}
      </button>
    </section>
  );
}
