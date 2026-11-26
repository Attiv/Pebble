import { useCallback, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { useQueryClient } from "@tanstack/react-query";
import { useVirtualizer } from "@tanstack/react-virtual";
import { Archive, Check, ChevronDown, Inbox, Mail, RefreshCw, Trash2, X } from "lucide-react";
import {
  archiveMessage,
  batchArchive,
  batchDelete,
  batchMarkRead,
  deleteMessage,
  triggerSync,
  updateMessageFlags,
} from "@pebble/shared/api";
import type { Account, Folder } from "@pebble/shared/api";
import { patchMessagesCache, useMessagesQuery } from "@pebble/shared/hooks";
import { accountBadges, extractErrorMessage, folderIdsForSelection } from "@pebble/shared/lib";
import { useMailStore, useToastStore } from "@pebble/shared/stores";
import { MessageListSkeleton } from "@pebble/shared/components";
import SwipeableMessageRow from "./SwipeableMessageRow";

interface Props {
  accounts: Account[];
  folders: Folder[];
  onOpenFolderSheet: () => void;
  onAddAccount: () => void;
}

export default function MobileInboxView({
  accounts,
  folders,
  onOpenFolderSheet,
  onAddAccount,
}: Props) {
  const { t } = useTranslation();
  const queryClient = useQueryClient();
  const addToast = useToastStore((s) => s.addToast);

  const activeAccountId = useMailStore((s) => s.activeAccountId);
  const activeFolderId = useMailStore((s) => s.activeFolderId);
  const setSelectedMessage = useMailStore((s) => s.setSelectedMessage);
  const batchMode = useMailStore((s) => s.batchMode);
  const selectedMessageIds = useMailStore((s) => s.selectedMessageIds);
  const toggleBatchMode = useMailStore((s) => s.toggleBatchMode);
  const toggleMessageSelection = useMailStore((s) => s.toggleMessageSelection);
  const clearSelection = useMailStore((s) => s.clearSelection);

  const [syncing, setSyncing] = useState(false);
  const scrollRef = useRef<HTMLDivElement>(null);

  const selectedFolderIds = folderIdsForSelection(activeFolderId, folders);
  const queryFolderId = selectedFolderIds[0] ?? null;
  const queryFolderIds = selectedFolderIds.length > 1 ? selectedFolderIds : undefined;

  const { data: messages = [], isLoading, hasNextPage, isFetchingNextPage, fetchNextPage } =
    useMessagesQuery(queryFolderId, queryFolderIds);

  const showAccountBadges = !activeAccountId && accounts.length > 1;
  const badgesById = showAccountBadges ? accountBadges(accounts) : undefined;

  const currentAccount = accounts.find((a) => a.id === activeAccountId);
  const currentFolder = folders.find((f) => f.id === activeFolderId);
  const headerTitle = currentFolder?.name || t("sidebar.inbox", "Inbox");
  const headerSub = currentAccount
    ? currentAccount.account_label || currentAccount.email
    : t("sidebar.allAccounts", "All Inboxes");

  const invalidate = useCallback(() => {
    void queryClient.invalidateQueries({ queryKey: ["messages"] });
    void queryClient.invalidateQueries({ queryKey: ["account-unread-counts"] });
    void queryClient.invalidateQueries({ queryKey: ["folder-unread-counts"] });
  }, [queryClient]);

  const handleRefresh = useCallback(async () => {
    const targets = activeAccountId ? [activeAccountId] : accounts.map((a) => a.id);
    if (targets.length === 0 || syncing) return;
    setSyncing(true);
    try {
      for (const id of targets) {
        await triggerSync(id, "manual");
      }
      invalidate();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setSyncing(false);
    }
  }, [activeAccountId, accounts, syncing, invalidate, addToast]);

  const handleArchive = useCallback(
    async (id: string) => {
      try {
        await archiveMessage(id);
        invalidate();
        addToast({ message: t("messageActions.archived", "Archived"), type: "success" });
      } catch (err) {
        addToast({ message: extractErrorMessage(err), type: "error" });
      }
    },
    [invalidate, addToast, t],
  );

  const handleDelete = useCallback(
    async (id: string) => {
      try {
        await deleteMessage(id);
        invalidate();
        addToast({ message: t("messageActions.deleted", "Moved to trash"), type: "info" });
      } catch (err) {
        addToast({ message: extractErrorMessage(err), type: "error" });
      }
    },
    [invalidate, addToast, t],
  );

  const handleToggleRead = useCallback(
    async (id: string, nextRead: boolean) => {
      patchMessagesCache(queryClient, (page) =>
        page.map((m) => (m.id === id ? { ...m, is_read: nextRead } : m)),
      );
      try {
        await updateMessageFlags(id, nextRead, undefined, true);
        invalidate();
      } catch (err) {
        addToast({ message: extractErrorMessage(err), type: "error" });
        invalidate();
      }
    },
    [queryClient, invalidate, addToast],
  );

  const handleToggleStar = useCallback(
    async (id: string, nextStarred: boolean) => {
      patchMessagesCache(queryClient, (page) =>
        page.map((m) => (m.id === id ? { ...m, is_starred: nextStarred } : m)),
      );
      try {
        await updateMessageFlags(id, undefined, nextStarred, true);
        invalidate();
      } catch (err) {
        addToast({ message: extractErrorMessage(err), type: "error" });
        invalidate();
      }
    },
    [queryClient, invalidate, addToast],
  );

  const handleBatch = async (kind: "archive" | "delete" | "read") => {
    const ids = Array.from(selectedMessageIds);
    if (ids.length === 0) return;
    try {
      if (kind === "archive") await batchArchive(ids);
      else if (kind === "delete") await batchDelete(ids);
      else await batchMarkRead(ids, true);
      clearSelection();
      toggleBatchMode();
      invalidate();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const virtualizer = useVirtualizer({
    count: messages.length,
    getScrollElement: () => scrollRef.current,
    estimateSize: () => 92,
    overscan: 6,
  });

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%", minHeight: 0 }}>
      <header className="mobile-topbar">
        {batchMode ? (
          <>
            <button
              type="button"
              className="mobile-tap"
              onClick={toggleBatchMode}
              style={{
                display: "inline-flex",
                alignItems: "center",
                gap: 6,
                border: "none",
                background: "transparent",
                color: "var(--color-text-primary)",
                fontSize: 15,
                fontWeight: 600,
              }}
            >
              <X size={20} />
              {selectedMessageIds.size}
            </button>
            <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
              <button
                type="button"
                className="mobile-tap"
                aria-label={t("messageActions.markRead", "Mark read")}
                onClick={() => void handleBatch("read")}
                style={{ border: "none", background: "transparent", color: "var(--color-text-primary)" }}
              >
                <Check size={20} />
              </button>
              <button
                type="button"
                className="mobile-tap"
                aria-label={t("messageActions.archive", "Archive")}
                onClick={() => void handleBatch("archive")}
                style={{ border: "none", background: "transparent", color: "var(--color-text-primary)" }}
              >
                <Archive size={20} />
              </button>
              <button
                type="button"
                className="mobile-tap"
                aria-label={t("messageActions.delete", "Delete")}
                onClick={() => void handleBatch("delete")}
                style={{ border: "none", background: "transparent", color: "#dc2626" }}
              >
                <Trash2 size={20} />
              </button>
            </div>
          </>
        ) : (
          <>
            <button
              type="button"
              className="mobile-tap"
              onClick={onOpenFolderSheet}
              style={{
                display: "flex",
                flexDirection: "column",
                alignItems: "flex-start",
                justifyContent: "center",
                border: "none",
                background: "transparent",
                color: "var(--color-text-primary)",
                padding: "2px 4px",
                minWidth: 0,
              }}
            >
              <span style={{ display: "inline-flex", alignItems: "center", gap: 4, fontSize: 18, fontWeight: 700 }}>
                {headerTitle}
                <ChevronDown size={16} color="var(--color-text-secondary)" />
              </span>
              <span
                style={{
                  fontSize: 12,
                  color: "var(--color-text-secondary)",
                  maxWidth: "65vw",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {headerSub}
              </span>
            </button>

            <button
              type="button"
              className="mobile-tap"
              aria-label={t("inbox.syncNow", "Sync now")}
              disabled={syncing}
              onClick={() => void handleRefresh()}
              style={{
                display: "inline-flex",
                alignItems: "center",
                justifyContent: "center",
                border: "none",
                background: "transparent",
                color: "var(--color-text-secondary)",
              }}
            >
              <RefreshCw
                size={20}
                style={{
                  transform: syncing ? "rotate(360deg)" : undefined,
                  transition: syncing ? "transform 700ms linear" : undefined,
                }}
              />
            </button>
          </>
        )}
      </header>

      {accounts.length === 0 ? (
        <div
          style={{
            flex: 1,
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            justifyContent: "center",
            padding: 28,
            textAlign: "center",
            gap: 12,
          }}
        >
          <Mail size={44} strokeWidth={1.3} color="var(--color-accent)" />
          <div style={{ fontSize: 18, fontWeight: 700 }}>
            {t("inbox.welcome", "Welcome to Pebble")}
          </div>
          <p style={{ margin: 0, fontSize: 14, color: "var(--color-text-secondary)", maxWidth: 280 }}>
            {t("inbox.addAccountHint", "Add an email account to start reading locally on your device.")}
          </p>
          <button
            type="button"
            className="mobile-tap"
            onClick={onAddAccount}
            style={{
              marginTop: 6,
              padding: "12px 24px",
              borderRadius: 12,
              border: "none",
              background: "var(--color-accent)",
              color: "#fff",
              fontSize: 15,
              fontWeight: 600,
            }}
          >
            {t("settings.addAccount", "Add Account")}
          </button>
        </div>
      ) : isLoading ? (
        <div className="mobile-scroll" style={{ padding: 12 }}>
          <MessageListSkeleton />
        </div>
      ) : messages.length === 0 ? (
        <div
          style={{
            flex: 1,
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
            justifyContent: "center",
            padding: 28,
            gap: 10,
            color: "var(--color-text-secondary)",
          }}
        >
          <Inbox size={36} strokeWidth={1.3} />
          <span style={{ fontSize: 15 }}>{t("common.noMessages", "Inbox is quiet")}</span>
          <button
            type="button"
            className="mobile-tap"
            onClick={() => void handleRefresh()}
            style={{
              padding: "8px 16px",
              borderRadius: 10,
              border: "1px solid var(--color-border)",
              background: "transparent",
              color: "var(--color-text-primary)",
              fontSize: 14,
            }}
          >
            {t("inbox.syncNow", "Sync now")}
          </button>
        </div>
      ) : (
        <div
          ref={scrollRef}
          className="mobile-scroll"
          onScroll={(e) => {
            const el = e.currentTarget;
            if (
              hasNextPage &&
              !isFetchingNextPage &&
              el.scrollTop + el.clientHeight >= el.scrollHeight - 280
            ) {
              void fetchNextPage();
            }
          }}
        >
          <div style={{ height: virtualizer.getTotalSize(), position: "relative" }}>
            {virtualizer.getVirtualItems().map((item) => {
              const msg = messages[item.index];
              if (!msg) return null;
              return (
                <div
                  key={msg.id}
                  data-index={item.index}
                  ref={virtualizer.measureElement}
                  style={{
                    position: "absolute",
                    top: 0,
                    left: 0,
                    width: "100%",
                    transform: `translateY(${item.start}px)`,
                  }}
                >
                  <SwipeableMessageRow
                    message={msg}
                    accountBadge={badgesById?.get(msg.account_id)}
                    batchMode={batchMode}
                    selected={selectedMessageIds.has(msg.id)}
                    onOpen={(id) => setSelectedMessage(id)}
                    onToggleSelect={toggleMessageSelection}
                    onLongPress={(id) => {
                      if (!batchMode) toggleBatchMode();
                      toggleMessageSelection(id);
                    }}
                    onArchive={(id) => void handleArchive(id)}
                    onDelete={(id) => void handleDelete(id)}
                    onToggleRead={(id, read) => void handleToggleRead(id, read)}
                    onToggleStar={(id, star) => void handleToggleStar(id, star)}
                  />
                </div>
              );
            })}
          </div>
          {isFetchingNextPage && (
            <div style={{ padding: 16, textAlign: "center", fontSize: 13, color: "var(--color-text-secondary)" }}>
              {t("common.loading", "Loading...")}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
