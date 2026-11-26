import { useState } from "react";
import { useTranslation } from "react-i18next";
import { useQueryClient } from "@tanstack/react-query";
import {
  Archive,
  ChevronLeft,
  Clock,
  Forward,
  Reply,
  ReplyAll,
  Sparkles,
  Star,
  Trash2,
} from "lucide-react";
import {
  archiveMessage,
  deleteMessage,
  snoozeMessage,
  trustSender,
  updateMessageFlags,
} from "@pebble/shared/api";
import type { PrivacyMode } from "@pebble/shared/api";
import { useMessageLoader } from "@pebble/shared/hooks";
import { defaultPrivacyMode, extractErrorMessage, getMessageTheme } from "@pebble/shared/lib";
import { useComposeStore, useToastStore, useUIStore } from "@pebble/shared/stores";
import {
  AiSummaryCard,
  AttachmentList,
  MeetingInviteCard,
  PrivacyBanner,
  ShadowDomEmail,
  Spinner,
} from "@pebble/shared/components";

interface Props {
  messageId: string;
  onBack: () => void;
}

export default function MobileMessageDetail({ messageId, onBack }: Props) {
  const { t } = useTranslation();
  const queryClient = useQueryClient();
  const addToast = useToastStore((s) => s.addToast);
  const messageThemeId = useUIStore((s) => s.messageTheme);
  const openCompose = useComposeStore((s) => s.openCompose);

  const [privacyMode, setPrivacyMode] = useState<PrivacyMode>(() => defaultPrivacyMode());
  const { message, rendered, loading } = useMessageLoader(messageId, privacyMode);
  const [showAiSummary, setShowAiSummary] = useState(false);
  const [showSnoozeSheet, setShowSnoozeSheet] = useState(false);

  const handleArchive = async () => {
    if (!message) return;
    try {
      await archiveMessage(message.id);
      void queryClient.invalidateQueries({ queryKey: ["messages"] });
      onBack();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const handleDelete = async () => {
    if (!message) return;
    try {
      await deleteMessage(message.id);
      void queryClient.invalidateQueries({ queryKey: ["messages"] });
      onBack();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const handleToggleStar = async () => {
    if (!message) return;
    try {
      await updateMessageFlags(message.id, undefined, !message.is_starred, true);
      void queryClient.invalidateQueries({ queryKey: ["messages"] });
      void queryClient.invalidateQueries({ queryKey: ["message", message.id] });
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const handleSnoozeHours = async (hours: number) => {
    if (!message) return;
    setShowSnoozeSheet(false);
    try {
      const until = Math.floor(Date.now() / 1000) + hours * 3600;
      await snoozeMessage(message.id, until, "inbox");
      void queryClient.invalidateQueries({ queryKey: ["messages"] });
      void queryClient.invalidateQueries({ queryKey: ["snoozed"] });
      addToast({ message: t("snooze.scheduled", "Snoozed"), type: "success" });
      onBack();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const theme = getMessageTheme(messageThemeId);

  return (
    <div className="mobile-stack-overlay" role="region" aria-label={t("message.detail", "Message")}>
      <header className="mobile-topbar">
        <button
          type="button"
          className="mobile-tap"
          onClick={onBack}
          aria-label={t("common.back", "Back")}
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 2,
            border: "none",
            background: "transparent",
            color: "var(--color-text-primary)",
            fontSize: 15,
            fontWeight: 500,
            padding: "4px 6px 4px 0",
          }}
        >
          <ChevronLeft size={22} />
          {t("common.back", "Back")}
        </button>

        {message && (
          <div style={{ display: "flex", alignItems: "center", gap: 2 }}>
            <button
              type="button"
              className="mobile-tap"
              aria-label={t("ai.summarize", "AI Summary")}
              onClick={() => setShowAiSummary((v) => !v)}
              style={{
                border: "none",
                background: "transparent",
                color: showAiSummary ? "var(--color-accent)" : "var(--color-text-secondary)",
              }}
            >
              <Sparkles size={19} />
            </button>
            <button
              type="button"
              className="mobile-tap"
              aria-label={t("snooze.title", "Snooze")}
              onClick={() => setShowSnoozeSheet(true)}
              style={{ border: "none", background: "transparent", color: "var(--color-text-secondary)" }}
            >
              <Clock size={19} />
            </button>
            <button
              type="button"
              className="mobile-tap"
              aria-label={t("messageActions.star", "Star")}
              onClick={() => void handleToggleStar()}
              style={{
                border: "none",
                background: "transparent",
                color: message.is_starred ? "#eab308" : "var(--color-text-secondary)",
              }}
            >
              <Star size={19} fill={message.is_starred ? "#eab308" : "none"} />
            </button>
            <button
              type="button"
              className="mobile-tap"
              aria-label={t("messageActions.archive", "Archive")}
              onClick={() => void handleArchive()}
              style={{ border: "none", background: "transparent", color: "var(--color-text-secondary)" }}
            >
              <Archive size={19} />
            </button>
            <button
              type="button"
              className="mobile-tap"
              aria-label={t("messageActions.delete", "Delete")}
              onClick={() => void handleDelete()}
              style={{ border: "none", background: "transparent", color: "#dc2626" }}
            >
              <Trash2 size={19} />
            </button>
          </div>
        )}
      </header>

      <div className="mobile-scroll" style={{ padding: "16px 16px 24px" }}>
        {loading ? (
          <div style={{ display: "flex", justifyContent: "center", paddingTop: 64 }}>
            <Spinner />
          </div>
        ) : !message ? (
          <div style={{ textAlign: "center", paddingTop: 64, color: "var(--color-text-secondary)" }}>
            {t("message.notFound", "Message unavailable")}
          </div>
        ) : (
          <article style={{ display: "flex", flexDirection: "column", gap: 14 }}>
            <h1 style={{ margin: 0, fontSize: 20, lineHeight: 1.32, fontWeight: 700 }}>
              {message.subject || "(No subject)"}
            </h1>

            <div
              style={{
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
                gap: 10,
                paddingBottom: 12,
                borderBottom: "1px solid var(--color-border)",
              }}
            >
              <div style={{ minWidth: 0 }}>
                <div style={{ fontSize: 15, fontWeight: 600 }}>
                  {message.from_name || message.from_address}
                </div>
                <div
                  style={{
                    fontSize: 12,
                    color: "var(--color-text-secondary)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {message.from_address}
                </div>
              </div>
              <time style={{ fontSize: 12, color: "var(--color-text-secondary)", flexShrink: 0 }}>
                {new Date(message.date * 1000).toLocaleString([], {
                  month: "short",
                  day: "numeric",
                  hour: "2-digit",
                  minute: "2-digit",
                })}
              </time>
            </div>

            {rendered && (
              <PrivacyBanner
                rendered={rendered}
                onLoadImages={() => setPrivacyMode("LoadOnce")}
                onTrustSender={async (trustType) => {
                  await trustSender(message.account_id, message.from_address, trustType);
                  setPrivacyMode(trustType === "all" ? "Off" : "LoadOnce");
                }}
              />
            )}

            {showAiSummary && (
              <AiSummaryCard messageId={message.id} onClose={() => setShowAiSummary(false)} />
            )}

            <MeetingInviteCard
              messageId={message.id}
              subject={message.subject}
              hasAttachments={message.has_attachments}
              bodyHtml={message.body_html_raw}
              bodyText={message.body_text}
            />

            <div className="mobile-email-reader-wrap">
              {rendered?.html ? (
                <ShadowDomEmail html={rendered.html} theme={theme} />
              ) : (
                <pre
                  style={{
                    margin: 0,
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    fontFamily: "inherit",
                    fontSize: 15,
                    lineHeight: 1.6,
                  }}
                >
                  {message.body_text || ""}
                </pre>
              )}
            </div>

            {message.has_attachments && <AttachmentList messageId={message.id} />}
          </article>
        )}
      </div>

      {message && (
        <footer
          style={{
            display: "grid",
            gridTemplateColumns: "repeat(3, minmax(0, 1fr))",
            gap: 8,
            padding: "8px 14px calc(8px + var(--sab))",
            background: "var(--mobile-bar-bg)",
            borderTop: "1px solid var(--color-border)",
          }}
        >
          <button
            type="button"
            className="mobile-tap"
            onClick={() => openCompose("reply", message)}
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              gap: 6,
              borderRadius: 10,
              border: "1px solid var(--color-border)",
              background: "var(--mobile-surface)",
              color: "var(--color-text-primary)",
              fontSize: 13,
              fontWeight: 600,
            }}
          >
            <Reply size={16} />
            {t("messageActions.reply", "Reply")}
          </button>
          <button
            type="button"
            className="mobile-tap"
            onClick={() => openCompose("reply-all", message)}
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              gap: 6,
              borderRadius: 10,
              border: "1px solid var(--color-border)",
              background: "var(--mobile-surface)",
              color: "var(--color-text-primary)",
              fontSize: 13,
              fontWeight: 600,
            }}
          >
            <ReplyAll size={16} />
            {t("messageActions.replyAll", "Reply All")}
          </button>
          <button
            type="button"
            className="mobile-tap"
            onClick={() => openCompose("forward", message)}
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              gap: 6,
              borderRadius: 10,
              border: "1px solid var(--color-border)",
              background: "var(--mobile-surface)",
              color: "var(--color-text-primary)",
              fontSize: 13,
              fontWeight: 600,
            }}
          >
            <Forward size={16} />
            {t("messageActions.forward", "Forward")}
          </button>
        </footer>
      )}

      {showSnoozeSheet && (
        <div
          className="mobile-sheet-backdrop"
          onClick={(e) => {
            if (e.target === e.currentTarget) setShowSnoozeSheet(false);
          }}
        >
          <div className="mobile-sheet-panel" style={{ padding: "14px 16px calc(16px + var(--sab))" }}>
            <div style={{ fontSize: 16, fontWeight: 700, marginBottom: 12 }}>
              {t("snooze.title", "Snooze until")}
            </div>
            <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
              {[
                { label: t("snooze.in3Hours", "Later today (+3h)"), hours: 3 },
                { label: t("snooze.tomorrow", "Tomorrow (+24h)"), hours: 24 },
                { label: t("snooze.nextWeek", "Next week (+7d)"), hours: 168 },
              ].map((opt) => (
                <button
                  key={opt.hours}
                  type="button"
                  className="mobile-tap"
                  onClick={() => void handleSnoozeHours(opt.hours)}
                  style={{
                    padding: "12px 14px",
                    borderRadius: 12,
                    border: "1px solid var(--color-border)",
                    background: "var(--mobile-card)",
                    color: "var(--color-text-primary)",
                    fontSize: 14,
                    fontWeight: 500,
                    textAlign: "left",
                  }}
                >
                  {opt.label}
                </button>
              ))}
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
