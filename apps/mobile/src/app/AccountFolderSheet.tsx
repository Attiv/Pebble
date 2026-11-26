import { useEffect } from "react";
import { useTranslation } from "react-i18next";
import { Check, Folder as FolderIcon, Inbox, Plus, Send, Star, Trash2, Archive, X } from "lucide-react";
import type { Account, Folder } from "@pebble/shared/api";
import { useAccountUnreadCounts } from "@pebble/shared/hooks";

interface Props {
  open: boolean;
  accounts: Account[];
  folders: Folder[];
  activeAccountId: string | null;
  activeFolderId: string | null;
  onSelectAccount: (accountId: string | null) => void;
  onSelectFolder: (folderId: string) => void;
  onAddAccount: () => void;
  onClose: () => void;
}

function folderIcon(role: Folder["role"]) {
  switch (role) {
    case "inbox":
      return <Inbox size={18} />;
    case "sent":
      return <Send size={18} />;
    case "trash":
      return <Trash2 size={18} />;
    case "archive":
      return <Archive size={18} />;
    default:
      return <FolderIcon size={18} />;
  }
}

export default function AccountFolderSheet({
  open,
  accounts,
  folders,
  activeAccountId,
  activeFolderId,
  onSelectAccount,
  onSelectFolder,
  onAddAccount,
  onClose,
}: Props) {
  const { t } = useTranslation();
  const unreadCounts = useAccountUnreadCounts();

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open, onClose]);

  if (!open) return null;

  const totalUnread = Object.values(unreadCounts).reduce((sum, n) => sum + n, 0);

  return (
    <div
      className="mobile-sheet-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={t("sidebar.accounts", "Accounts & Folders")}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div className="mobile-sheet-panel">
        <div
          style={{
            width: 36,
            height: 4,
            borderRadius: 2,
            background: "var(--color-border)",
            margin: "10px auto 6px",
          }}
        />
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            padding: "4px 16px 10px",
            borderBottom: "1px solid var(--color-border)",
          }}
        >
          <span style={{ fontSize: 16, fontWeight: 600 }}>
            {t("sidebar.mailboxes", "Mailboxes")}
          </span>
          <button
            type="button"
            className="mobile-tap"
            onClick={onClose}
            aria-label={t("common.close", "Close")}
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              border: "none",
              background: "transparent",
              color: "var(--color-text-secondary)",
            }}
          >
            <X size={20} />
          </button>
        </div>

        <div className="mobile-scroll" style={{ padding: "12px 14px" }}>
          <div style={{ display: "flex", flexDirection: "column", gap: 6, marginBottom: 16 }}>
            <button
              type="button"
              className="mobile-tap"
              onClick={() => {
                onSelectAccount(null);
                onClose();
              }}
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                padding: "10px 12px",
                borderRadius: 12,
                border: "1px solid var(--color-border)",
                background: activeAccountId === null ? "var(--color-sidebar-active)" : "transparent",
                color: "var(--color-text-primary)",
                textAlign: "left",
              }}
            >
              <span style={{ display: "flex", alignItems: "center", gap: 10, fontSize: 14, fontWeight: 600 }}>
                <Star size={16} color="var(--color-accent)" />
                {t("sidebar.allAccounts", "All Inboxes")}
              </span>
              <span style={{ display: "flex", alignItems: "center", gap: 8 }}>
                {totalUnread > 0 && (
                  <span
                    style={{
                      fontSize: 12,
                      fontWeight: 600,
                      color: "var(--color-accent)",
                    }}
                  >
                    {totalUnread > 99 ? "99+" : totalUnread}
                  </span>
                )}
                {activeAccountId === null && <Check size={16} color="var(--color-accent)" />}
              </span>
            </button>

            {accounts.map((acc) => {
              const isSelected = activeAccountId === acc.id;
              const unread = unreadCounts[acc.id] ?? 0;
              return (
                <button
                  key={acc.id}
                  type="button"
                  className="mobile-tap"
                  onClick={() => {
                    onSelectAccount(acc.id);
                    onClose();
                  }}
                  style={{
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "space-between",
                    padding: "10px 12px",
                    borderRadius: 12,
                    border: "1px solid var(--color-border)",
                    background: isSelected ? "var(--color-sidebar-active)" : "transparent",
                    color: "var(--color-text-primary)",
                    textAlign: "left",
                  }}
                >
                  <span style={{ display: "flex", alignItems: "center", gap: 10, minWidth: 0 }}>
                    <span
                      style={{
                        width: 28,
                        height: 28,
                        borderRadius: "50%",
                        background: acc.color || "var(--color-accent)",
                        color: "#fff",
                        display: "inline-flex",
                        alignItems: "center",
                        justifyContent: "center",
                        fontSize: 12,
                        fontWeight: 700,
                        flexShrink: 0,
                      }}
                    >
                      {(acc.display_name || acc.email).slice(0, 1).toUpperCase()}
                    </span>
                    <span style={{ minWidth: 0 }}>
                      <span
                        style={{
                          display: "block",
                          fontSize: 14,
                          fontWeight: 600,
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                        }}
                      >
                        {acc.account_label || acc.display_name || acc.email}
                      </span>
                      <span
                        style={{
                          display: "block",
                          fontSize: 12,
                          color: "var(--color-text-secondary)",
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                        }}
                      >
                        {acc.email}
                      </span>
                    </span>
                  </span>
                  <span style={{ display: "flex", alignItems: "center", gap: 8 }}>
                    {unread > 0 && (
                      <span style={{ fontSize: 12, fontWeight: 600, color: "var(--color-accent)" }}>
                        {unread > 99 ? "99+" : unread}
                      </span>
                    )}
                    {isSelected && <Check size={16} color="var(--color-accent)" />}
                  </span>
                </button>
              );
            })}

            <button
              type="button"
              className="mobile-tap"
              onClick={() => {
                onClose();
                onAddAccount();
              }}
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                padding: "10px 12px",
                borderRadius: 12,
                border: "1px dashed var(--color-border)",
                background: "transparent",
                color: "var(--color-accent)",
                fontSize: 14,
                fontWeight: 600,
              }}
            >
              <Plus size={16} />
              {t("settings.addAccount", "Add Account")}
            </button>
          </div>

          {folders.length > 0 && (
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <div
                style={{
                  fontSize: 12,
                  fontWeight: 600,
                  color: "var(--color-text-secondary)",
                  padding: "4px 6px",
                }}
              >
                {t("sidebar.folders", "Folders")}
              </div>
              {folders.map((folder) => {
                const selected = folder.id === activeFolderId;
                return (
                  <button
                    key={folder.id}
                    type="button"
                    className="mobile-tap"
                    onClick={() => {
                      onSelectFolder(folder.id);
                      onClose();
                    }}
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      padding: "10px 12px",
                      borderRadius: 10,
                      border: "none",
                      background: selected ? "var(--color-sidebar-active)" : "transparent",
                      color: selected ? "var(--color-accent)" : "var(--color-text-primary)",
                      fontSize: 14,
                      fontWeight: selected ? 600 : 400,
                      textAlign: "left",
                    }}
                  >
                    <span style={{ display: "flex", alignItems: "center", gap: 10 }}>
                      {folderIcon(folder.role)}
                      {folder.name}
                    </span>
                    {selected && <Check size={16} />}
                  </button>
                );
              })}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
