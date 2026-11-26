import { useCallback, useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { Inbox, Kanban, PenSquare, Search, Settings, WifiOff } from "lucide-react";
import {
  useAccountsQuery,
  useAccountUnreadCounts,
  useFoldersForAccountsQuery,
  useNetworkStatus,
} from "@pebble/shared/hooks";
import {
  applyThemeToDom,
  useComposeStore,
  useConfirmStore,
  useMailStore,
  useUIStore,
} from "@pebble/shared/stores";
import { AccountSetup, ConfirmDialog, ToastContainer } from "@pebble/shared/components";
import { useMobileLifecycle } from "@mobile/hooks/useMobileLifecycle";
import { useVisualViewportKeyboardOffset } from "@mobile/hooks/useVisualViewport";
import AccountFolderSheet from "./AccountFolderSheet";
import MobileInboxView from "@mobile/features/inbox/MobileInboxView";
import MobileMessageDetail from "@mobile/features/inbox/MobileMessageDetail";
import MobileComposeView from "@mobile/features/compose/MobileComposeView";
import MobileKanbanView from "@mobile/features/kanban/MobileKanbanView";
import MobileSearchView from "@mobile/features/search/MobileSearchView";
import MobileSettingsView, { type MobileSettingsSectionId } from "@mobile/features/settings/MobileSettingsView";

type MobileTab = "inbox" | "kanban" | "search" | "settings";

export default function MobileShell() {
  const { t } = useTranslation();
  const theme = useUIStore((s) => s.theme);
  const animationsEnabled = useUIStore((s) => s.animationsEnabled);
  const networkStatus = useUIStore((s) => s.networkStatus);
  const activeView = useUIStore((s) => s.activeView);
  const setActiveView = useUIStore((s) => s.setActiveView);

  const activeAccountId = useMailStore((s) => s.activeAccountId);
  const activeFolderId = useMailStore((s) => s.activeFolderId);
  const selectedMessageId = useMailStore((s) => s.selectedMessageId);
  const setActiveAccountId = useMailStore((s) => s.setActiveAccountId);
  const setActiveFolderId = useMailStore((s) => s.setActiveFolderId);
  const setSelectedMessage = useMailStore((s) => s.setSelectedMessage);

  const openCompose = useComposeStore((s) => s.openCompose);
  const closeCompose = useComposeStore((s) => s.closeCompose);
  const composeKey = useComposeStore((s) => s.composeKey);
  const confirmState = useConfirmStore();

  const [tab, setTab] = useState<MobileTab>("inbox");
  const [settingsSection, setSettingsSection] = useState<MobileSettingsSectionId | null>(null);
  const [folderSheetOpen, setFolderSheetOpen] = useState(false);
  const [accountSetupOpen, setAccountSetupOpen] = useState(false);

  const { data: accounts = [] } = useAccountsQuery();
  const folderAccountIds = useMemo(
    () => (activeAccountId ? [activeAccountId] : accounts.map((a) => a.id)),
    [accounts, activeAccountId],
  );
  const { data: folders = [] } = useFoldersForAccountsQuery(folderAccountIds);
  const unreadCounts = useAccountUnreadCounts();
  const totalUnread = useMemo(
    () => Object.values(unreadCounts).reduce((sum, n) => sum + n, 0),
    [unreadCounts],
  );

  useNetworkStatus();
  useVisualViewportKeyboardOffset();

  // Auto-select Inbox folder when folders first load
  useEffect(() => {
    if (!activeFolderId && folders.length > 0) {
      const inbox = folders.find((f) => f.role === "inbox") ?? folders[0];
      if (inbox) setActiveFolderId(inbox.id);
    }
  }, [activeFolderId, folders, setActiveFolderId]);

  useEffect(() => {
    applyThemeToDom(theme);
    if (theme === "system") {
      const mql = window.matchMedia("(prefers-color-scheme: dark)");
      const onChange = () => applyThemeToDom("system");
      mql.addEventListener("change", onChange);
      return () => mql.removeEventListener("change", onChange);
    }
  }, [theme]);

  const handleHardwareBack = useCallback(() => {
    if (accountSetupOpen) {
      setAccountSetupOpen(false);
      return true;
    }
    if (activeView === "compose") {
      closeCompose();
      return true;
    }
    if (folderSheetOpen) {
      setFolderSheetOpen(false);
      return true;
    }
    if (selectedMessageId) {
      setSelectedMessage(null);
      return true;
    }
    if (tab === "settings" && settingsSection) {
      setSettingsSection(null);
      return true;
    }
    if (tab !== "inbox") {
      setTab("inbox");
      return true;
    }
    return false;
  }, [accountSetupOpen, activeView, closeCompose, folderSheetOpen, selectedMessageId, setSelectedMessage, settingsSection, tab]);

  useMobileLifecycle(handleHardwareBack);

  const composeOpen = activeView === "compose";

  return (
    <div
      className="mobile-shell"
      data-motion={animationsEnabled ? "enabled" : "disabled"}
    >
      {networkStatus !== "online" && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            gap: 6,
            padding: "6px 12px",
            background: "rgba(239, 68, 68, 0.12)",
            color: "#ef4444",
            fontSize: 12,
            fontWeight: 500,
          }}
        >
          <WifiOff size={14} />
          {t("status.offline", "Offline")}
        </div>
      )}

      <main style={{ flex: 1, minHeight: 0, display: "flex", flexDirection: "column" }}>
        {tab === "inbox" && (
          <MobileInboxView
            accounts={accounts}
            folders={folders}
            onOpenFolderSheet={() => setFolderSheetOpen(true)}
            onAddAccount={() => setAccountSetupOpen(true)}
          />
        )}
        {tab === "kanban" && <MobileKanbanView />}
        {tab === "search" && <MobileSearchView />}
        {tab === "settings" && (
          <MobileSettingsView
            accounts={accounts}
            onAddAccount={() => setAccountSetupOpen(true)}
            activeSection={settingsSection}
            onSelectSection={setSettingsSection}
          />
        )}
      </main>

      {tab === "inbox" && accounts.length > 0 && !selectedMessageId && !composeOpen && (
        <button
          type="button"
          className="mobile-fab"
          aria-label={t("compose.newMessage", "Compose")}
          onClick={() => openCompose("new")}
        >
          <PenSquare size={22} />
        </button>
      )}

      <nav className="mobile-tabbar" aria-label={t("nav.main", "Main navigation")}>
        {(
          [
            { id: "inbox", label: t("sidebar.inbox", "Inbox"), icon: Inbox, badge: totalUnread },
            { id: "kanban", label: t("sidebar.kanban", "Board"), icon: Kanban, badge: 0 },
            { id: "search", label: t("sidebar.search", "Search"), icon: Search, badge: 0 },
            { id: "settings", label: t("sidebar.settings", "Settings"), icon: Settings, badge: 0 },
          ] as const
        ).map((item) => {
          const Icon = item.icon;
          const active = tab === item.id;
          return (
            <button
              key={item.id}
              type="button"
              className="mobile-tap"
              aria-current={active ? "page" : undefined}
              onClick={() => {
                if (item.id === "settings" && tab === "settings") {
                  setSettingsSection(null);
                }
                setTab(item.id);
                setActiveView(item.id);
              }}
              style={{
                position: "relative",
                display: "flex",
                flexDirection: "column",
                alignItems: "center",
                justifyContent: "center",
                gap: 3,
                border: "none",
                background: "transparent",
                color: active ? "var(--color-accent)" : "var(--color-text-secondary)",
                fontSize: 11,
                fontWeight: active ? 700 : 500,
              }}
            >
              <span style={{ position: "relative", display: "inline-flex" }}>
                <Icon size={21} strokeWidth={active ? 2.2 : 1.8} />
                {item.badge > 0 && (
                  <span
                    style={{
                      position: "absolute",
                      top: -4,
                      right: -10,
                      minWidth: 16,
                      height: 16,
                      padding: "0 4px",
                      borderRadius: 999,
                      background: "var(--color-accent)",
                      color: "#fff",
                      fontSize: 10,
                      fontWeight: 700,
                      display: "inline-flex",
                      alignItems: "center",
                      justifyContent: "center",
                    }}
                  >
                    {item.badge > 99 ? "99+" : item.badge}
                  </span>
                )}
              </span>
              <span>{item.label}</span>
            </button>
          );
        })}
      </nav>

      {selectedMessageId && (
        <MobileMessageDetail
          messageId={selectedMessageId}
          onBack={() => setSelectedMessage(null)}
        />
      )}

      {composeOpen && (
        <MobileComposeView
          key={composeKey}
          accounts={accounts}
          onClose={() => closeCompose()}
        />
      )}

      <AccountFolderSheet
        open={folderSheetOpen}
        accounts={accounts}
        folders={folders}
        activeAccountId={activeAccountId}
        activeFolderId={activeFolderId}
        onSelectAccount={setActiveAccountId}
        onSelectFolder={setActiveFolderId}
        onAddAccount={() => setAccountSetupOpen(true)}
        onClose={() => setFolderSheetOpen(false)}
      />

      {accountSetupOpen && (
        <div
          className="mobile-compose-modal"
          role="dialog"
          aria-modal="true"
          style={{ paddingTop: "var(--sat)", overflowY: "auto" }}
        >
          <AccountSetup onClose={() => setAccountSetupOpen(false)} />
        </div>
      )}

      <ToastContainer />

      {confirmState.isOpen && (
        <ConfirmDialog
          title={confirmState.title}
          message={confirmState.message}
          destructive={confirmState.destructive}
          confirmLabel={confirmState.confirmLabel}
          cancelLabel={confirmState.cancelLabel}
          onConfirm={confirmState.handleConfirm}
          onCancel={confirmState.handleCancel}
        />
      )}
    </div>
  );
}
