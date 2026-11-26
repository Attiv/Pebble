import { Suspense, lazy, useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import {
  Bell,
  ChevronLeft,
  ChevronRight,
  Clock,
  CloudUpload,
  Filter,
  Globe,
  Info,
  Keyboard,
  Languages,
  Mail,
  Palette,
  Plus,
  Shield,
  SlidersHorizontal,
  Sparkles,
} from "lucide-react";
import { getPushConfig } from "@pebble/shared/api";
import type { Account, PushConfigView } from "@pebble/shared/api";
import { Spinner } from "@pebble/shared/components";
import MobilePushSettingsSection from "./MobilePushSettingsSection";

// Lazy-load the shared desktop Settings tabs so the initial mobile shell stays lightweight
const AccountsTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.AccountsTab })),
);
const GeneralTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.GeneralTab })),
);
const ProxyTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.ProxyTab })),
);
const AppearanceTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.AppearanceTab })),
);
const PrivacyTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.PrivacyTab })),
);
const RulesTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.RulesTab })),
);
const PendingOpsTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.PendingOpsTab })),
);
const TranslateTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.TranslateTab })),
);
const AiTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.AiTab })),
);
const ShortcutsTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.ShortcutsTab })),
);
const CloudSyncTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.CloudSyncTab })),
);
const AboutTab = lazy(() =>
  import("@pebble/shared/components").then((m) => ({ default: m.AboutTab })),
);

export type MobileSettingsSectionId =
  | "accounts"
  | "push"
  | "cloudSync"
  | "general"
  | "appearance"
  | "rules"
  | "privacy"
  | "remoteWrites"
  | "ai"
  | "translation"
  | "proxy"
  | "shortcuts"
  | "about";

interface Props {
  accounts: Account[];
  onAddAccount: () => void;
  activeSection: MobileSettingsSectionId | null;
  onSelectSection: (section: MobileSettingsSectionId | null) => void;
}

interface SectionMeta {
  id: MobileSettingsSectionId;
  labelKey: string;
  fallbackLabel: string;
  subtitleKey: string;
  fallbackSubtitle: string;
  icon: typeof Mail;
  iconBg: string;
  iconColor: string;
  badge?: string;
}

export default function MobileSettingsView({
  accounts,
  onAddAccount,
  activeSection,
  onSelectSection,
}: Props) {
  const { t } = useTranslation();
  const [pushCfg, setPushCfg] = useState<PushConfigView | null>(null);

  useEffect(() => {
    void getPushConfig()
      .then((cfg) => setPushCfg(cfg))
      .catch(() => {});
    const unlistenPromise = listen<PushConfigView>("mobile:push-config-updated", (event) => {
      if (event.payload) setPushCfg(event.payload);
    });
    return () => {
      void unlistenPromise.then((fn) => fn()).catch(() => {});
    };
  }, []);

  const groups: Array<{ titleKey: string; fallbackTitle: string; items: SectionMeta[] }> = [
    {
      titleKey: "settings.groupAccountsSync",
      fallbackTitle: "Accounts & Backup",
      items: [
        {
          id: "accounts",
          labelKey: "settings.accounts",
          fallbackLabel: "Accounts",
          subtitleKey: "settings.mobileAccountsDesc",
          fallbackSubtitle: "Mailboxes, IMAP/POP3/OAuth, signatures & folders",
          icon: Mail,
          iconBg: "rgba(212, 113, 78, 0.14)",
          iconColor: "var(--color-accent)",
          badge: String(accounts.length),
        },
        {
          id: "push",
          labelKey: "settings.pushNotifications",
          fallbackLabel: "Push Notifications (APNs / FCM)",
          subtitleKey: "settings.mobilePushDesc",
          fallbackSubtitle: "Wake-only relay & cloud credential wipe",
          icon: Bell,
          iconBg: "rgba(239, 68, 68, 0.12)",
          iconColor: "#ef4444",
          badge: pushCfg?.enabled ? t("common.on", "On") : t("common.off", "Off"),
        },
        {
          id: "cloudSync",
          labelKey: "settings.cloudSync",
          fallbackLabel: "Cloud Sync & Backup",
          subtitleKey: "settings.mobileCloudSyncDesc",
          fallbackSubtitle: "WebDAV sync, auto-backup & file import/export",
          icon: CloudUpload,
          iconBg: "rgba(59, 130, 246, 0.14)",
          iconColor: "#3b82f6",
        },
      ],
    },
    {
      titleKey: "settings.groupMailPreferences",
      fallbackTitle: "Mail & Preferences",
      items: [
        {
          id: "general",
          labelKey: "settings.general",
          fallbackLabel: "General",
          subtitleKey: "settings.mobileGeneralDesc",
          fallbackSubtitle: "Realtime sync mode, notifications & unread badges",
          icon: SlidersHorizontal,
          iconBg: "rgba(107, 114, 128, 0.14)",
          iconColor: "var(--color-text-secondary)",
        },
        {
          id: "appearance",
          labelKey: "settings.appearance",
          fallbackLabel: "Appearance",
          subtitleKey: "settings.mobileAppearanceDesc",
          fallbackSubtitle: "Theme, reading style, background, language & motion",
          icon: Palette,
          iconBg: "rgba(168, 85, 247, 0.14)",
          iconColor: "#a855f7",
        },
        {
          id: "rules",
          labelKey: "settings.rules",
          fallbackLabel: "Rules",
          subtitleKey: "settings.mobileRulesDesc",
          fallbackSubtitle: "Automated mail filters & JSON rules import/export",
          icon: Filter,
          iconBg: "rgba(245, 158, 11, 0.14)",
          iconColor: "#d97706",
        },
        {
          id: "privacy",
          labelKey: "settings.privacy",
          fallbackLabel: "Privacy & Tracking",
          subtitleKey: "settings.mobilePrivacyDesc",
          fallbackSubtitle: "Remote image blocking & trusted senders",
          icon: Shield,
          iconBg: "rgba(16, 185, 129, 0.14)",
          iconColor: "#10b981",
        },
        {
          id: "remoteWrites",
          labelKey: "settings.remoteWrites",
          fallbackLabel: "Pending Sync Operations",
          subtitleKey: "settings.mobileRemoteWritesDesc",
          fallbackSubtitle: "Inspect & retry queued offline mailbox changes",
          icon: Clock,
          iconBg: "rgba(234, 88, 12, 0.14)",
          iconColor: "#ea580c",
        },
      ],
    },
    {
      titleKey: "settings.groupIntelligenceNetwork",
      fallbackTitle: "AI, Translation & Network",
      items: [
        {
          id: "ai",
          labelKey: "settings.ai",
          fallbackLabel: "AI Assistant",
          subtitleKey: "settings.mobileAiDesc",
          fallbackSubtitle: "AI provider, API key & model selection",
          icon: Sparkles,
          iconBg: "rgba(236, 72, 153, 0.14)",
          iconColor: "#ec4899",
        },
        {
          id: "translation",
          labelKey: "settings.translation",
          fallbackLabel: "Translation",
          subtitleKey: "settings.mobileTranslateDesc",
          fallbackSubtitle: "Translation engines, API keys & target language",
          icon: Languages,
          iconBg: "rgba(14, 165, 233, 0.14)",
          iconColor: "#0ea5e9",
        },
        {
          id: "proxy",
          labelKey: "settings.proxy",
          fallbackLabel: "Proxy",
          subtitleKey: "settings.mobileProxyDesc",
          fallbackSubtitle: "Global & per-account SOCKS5 / HTTP proxy",
          icon: Globe,
          iconBg: "rgba(99, 102, 241, 0.14)",
          iconColor: "#6366f1",
        },
      ],
    },
    {
      titleKey: "settings.groupMore",
      fallbackTitle: "More",
      items: [
        {
          id: "shortcuts",
          labelKey: "settings.shortcuts",
          fallbackLabel: "Shortcuts",
          subtitleKey: "settings.mobileShortcutsDesc",
          fallbackSubtitle: "Keyboard shortcuts for hardware keyboards",
          icon: Keyboard,
          iconBg: "rgba(107, 114, 128, 0.14)",
          iconColor: "var(--color-text-secondary)",
        },
        {
          id: "about",
          labelKey: "settings.about",
          fallbackLabel: "About & Diagnostics",
          subtitleKey: "settings.mobileAboutDesc",
          fallbackSubtitle: "Version, search index rebuild & app logs",
          icon: Info,
          iconBg: "rgba(107, 114, 128, 0.14)",
          iconColor: "var(--color-text-secondary)",
        },
      ],
    },
  ];

  const allItems = groups.flatMap((g) => g.items);
  const currentMeta = activeSection ? allItems.find((item) => item.id === activeSection) : null;

  const renderSectionContent = (sectionId: MobileSettingsSectionId) => {
    switch (sectionId) {
      case "push":
        return <MobilePushSettingsSection onStatusChange={setPushCfg} />;
      case "accounts":
        return <AccountsTab />;
      case "general":
        return <GeneralTab />;
      case "proxy":
        return <ProxyTab />;
      case "appearance":
        return <AppearanceTab />;
      case "privacy":
        return <PrivacyTab />;
      case "rules":
        return <RulesTab />;
      case "remoteWrites":
        return <PendingOpsTab />;
      case "translation":
        return <TranslateTab />;
      case "ai":
        return <AiTab />;
      case "shortcuts":
        return <ShortcutsTab />;
      case "cloudSync":
        return <CloudSyncTab />;
      case "about":
        return <AboutTab />;
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%", minHeight: 0, position: "relative" }}>
      <header className="mobile-topbar">
        <span style={{ fontSize: 18, fontWeight: 700 }}>{t("sidebar.settings", "Settings")}</span>
        <button
          type="button"
          className="mobile-tap"
          onClick={onAddAccount}
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 4,
            padding: "6px 12px",
            borderRadius: 10,
            border: "none",
            background: "var(--color-accent)",
            color: "#fff",
            fontSize: 13,
            fontWeight: 600,
            minHeight: 36,
          }}
        >
          <Plus size={15} />
          {t("settings.addAccount", "Add Account")}
        </button>
      </header>

      <div
        className="mobile-scroll"
        style={{
          padding: "14px calc(14px + var(--sar)) 32px calc(14px + var(--sal))",
          display: "flex",
          flexDirection: "column",
          gap: 18,
        }}
      >
        {groups.map((group) => (
          <div key={group.titleKey} style={{ display: "flex", flexDirection: "column", gap: 6 }}>
            <div
              style={{
                paddingLeft: 8,
                fontSize: 12,
                fontWeight: 600,
                textTransform: "uppercase",
                letterSpacing: "0.04em",
                color: "var(--color-text-secondary)",
              }}
            >
              {t(group.titleKey, group.fallbackTitle)}
            </div>
            <div className="mobile-settings-group">
              {group.items.map((item) => {
                const Icon = item.icon;
                return (
                  <button
                    key={item.id}
                    type="button"
                    className="mobile-settings-row"
                    data-settings-section={item.id}
                    onClick={() => onSelectSection(item.id)}
                  >
                    <span style={{ display: "flex", alignItems: "center", gap: 12, minWidth: 0, flex: 1 }}>
                      <span
                        style={{
                          width: 34,
                          height: 34,
                          borderRadius: 9,
                          background: item.iconBg,
                          color: item.iconColor,
                          display: "inline-flex",
                          alignItems: "center",
                          justifyContent: "center",
                          flexShrink: 0,
                        }}
                      >
                        <Icon size={17} />
                      </span>
                      <span style={{ minWidth: 0, display: "flex", flexDirection: "column", gap: 2 }}>
                        <span style={{ fontSize: 15, fontWeight: 600, lineHeight: 1.25 }}>
                          {t(item.labelKey, item.fallbackLabel)}
                        </span>
                        <span
                          style={{
                            fontSize: 12,
                            color: "var(--color-text-secondary)",
                            lineHeight: 1.3,
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {t(item.subtitleKey, item.fallbackSubtitle)}
                        </span>
                      </span>
                    </span>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, flexShrink: 0 }}>
                      {item.badge !== undefined && (
                        <span
                          style={{
                            fontSize: 12,
                            fontWeight: 600,
                            padding: "2px 8px",
                            borderRadius: 999,
                            background: "var(--mobile-surface)",
                            color: "var(--color-text-secondary)",
                            border: "1px solid var(--color-border)",
                          }}
                        >
                          {item.badge}
                        </span>
                      )}
                      <ChevronRight size={17} color="var(--color-text-secondary)" />
                    </span>
                  </button>
                );
              })}
            </div>
          </div>
        ))}
      </div>

      {activeSection && currentMeta && (
        <div
          className="mobile-stack-overlay"
          role="region"
          aria-label={t(currentMeta.labelKey, currentMeta.fallbackLabel)}
        >
          <header className="mobile-topbar">
            <button
              type="button"
              className="mobile-tap"
              onClick={() => onSelectSection(null)}
              aria-label={t("common.back", "Back")}
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
                border: "none",
                background: "transparent",
                color: "var(--color-accent)",
                fontSize: 15,
                fontWeight: 600,
                padding: "4px 6px 4px 0",
              }}
            >
              <ChevronLeft size={21} />
              <span>{t("sidebar.settings", "Settings")}</span>
            </button>
            <span
              style={{
                fontSize: 16,
                fontWeight: 700,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
                flex: 1,
                textAlign: "center",
              }}
            >
              {t(currentMeta.labelKey, currentMeta.fallbackLabel)}
            </span>
            <span style={{ width: 64, flexShrink: 0 }} aria-hidden="true" />
          </header>

          <div className="mobile-scroll">
            <div className="mobile-settings-panel">
              <Suspense
                fallback={
                  <div style={{ display: "flex", justifyContent: "center", padding: "48px 0" }}>
                    <Spinner />
                  </div>
                }
              >
                {renderSectionContent(activeSection)}
              </Suspense>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
