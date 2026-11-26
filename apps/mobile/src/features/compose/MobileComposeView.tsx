import { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { Paperclip, Send, Undo2, X } from "lucide-react";
import {
  cleanupStagedComposeAttachment,
  sendEmail,
  stageComposeAttachment,
} from "@pebble/shared/api";
import type { Account } from "@pebble/shared/api";
import { ContactAutocomplete } from "@pebble/shared/components";
import { extractErrorMessage } from "@pebble/shared/lib";
import { useComposeStore, useMailStore, useToastStore } from "@pebble/shared/stores";

interface Props {
  accounts: Account[];
  onClose: () => void;
}

interface StagedFile {
  name: string;
  path: string;
}

const UNDO_SECONDS = 5;

export default function MobileComposeView({ accounts, onClose }: Props) {
  const { t } = useTranslation();
  const addToast = useToastStore((s) => s.addToast);
  const activeAccountId = useMailStore((s) => s.activeAccountId);
  const composeMode = useComposeStore((s) => s.composeMode);
  const replyTo = useComposeStore((s) => s.composeReplyTo);
  const prefill = useComposeStore((s) => s.composePrefill);
  const setComposeDirty = useComposeStore((s) => s.setComposeDirty);

  const initialAccountId =
    replyTo?.account_id || activeAccountId || accounts[0]?.id || "";
  const [accountId, setAccountId] = useState(initialAccountId);
  const [to, setTo] = useState<string[]>(() => {
    if (prefill?.to?.length) return prefill.to;
    if (replyTo && (composeMode === "reply" || composeMode === "reply-all")) {
      return [replyTo.from_address].filter(Boolean);
    }
    return [];
  });
  const [cc, setCc] = useState<string[]>(() => {
    if (prefill?.cc?.length) return prefill.cc;
    if (replyTo && composeMode === "reply-all") {
      return replyTo.cc_list.map((c) => c.address).filter(Boolean);
    }
    return [];
  });
  const [bcc, setBcc] = useState<string[]>(() => prefill?.bcc ?? []);
  const [showCcBcc, setShowCcBcc] = useState(cc.length > 0 || bcc.length > 0);
  const [subject, setSubject] = useState(() => {
    if (prefill?.subject) return prefill.subject;
    if (!replyTo) return "";
    const base = replyTo.subject || "";
    if (composeMode === "forward") {
      return /^fwd?:/i.test(base) ? base : `Fwd: ${base}`;
    }
    if (composeMode === "reply" || composeMode === "reply-all") {
      return /^re:/i.test(base) ? base : `Re: ${base}`;
    }
    return base;
  });
  const [body, setBody] = useState(() => prefill?.body ?? "");
  const [attachments, setAttachments] = useState<StagedFile[]>([]);
  const [undoCountdown, setUndoCountdown] = useState<number | null>(null);
  const [sending, setSending] = useState(false);

  const sendTimerRef = useRef<number | null>(null);
  const countdownRef = useRef<number | null>(null);
  const fileInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    const dirty = to.length > 0 || subject.trim().length > 0 || body.trim().length > 0 || attachments.length > 0;
    setComposeDirty(dirty);
  }, [to, subject, body, attachments, setComposeDirty]);

  useEffect(() => {
    return () => {
      if (sendTimerRef.current) window.clearTimeout(sendTimerRef.current);
      if (countdownRef.current) window.clearInterval(countdownRef.current);
    };
  }, []);

  const cancelPendingSend = () => {
    if (sendTimerRef.current) window.clearTimeout(sendTimerRef.current);
    if (countdownRef.current) window.clearInterval(countdownRef.current);
    sendTimerRef.current = null;
    countdownRef.current = null;
    setUndoCountdown(null);
  };

  const commitSend = async () => {
    cancelPendingSend();
    setSending(true);
    try {
      await sendEmail(
        accountId,
        to,
        cc,
        bcc,
        subject.trim(),
        body,
        undefined,
        replyTo?.message_id_header ?? undefined,
        attachments.length > 0 ? attachments.map((a) => a.path) : undefined,
      );
      setComposeDirty(false);
      addToast({ message: t("compose.sent", "Message sent"), type: "success" });
      onClose();
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    } finally {
      setSending(false);
    }
  };

  const handleQueueSend = () => {
    if (!accountId) {
      addToast({ message: t("compose.selectAccount", "Select a sender account"), type: "error" });
      return;
    }
    if (to.length === 0) {
      addToast({ message: t("compose.recipientRequired", "Add at least one recipient"), type: "error" });
      return;
    }
    setUndoCountdown(UNDO_SECONDS);
    countdownRef.current = window.setInterval(() => {
      setUndoCountdown((prev) => (prev !== null && prev > 1 ? prev - 1 : prev));
    }, 1000);
    sendTimerRef.current = window.setTimeout(() => {
      void commitSend();
    }, UNDO_SECONDS * 1000);
  };

  const handleAttachFiles = async (files: FileList | null) => {
    if (!files || files.length === 0) return;
    for (const file of Array.from(files)) {
      try {
        const buffer = await file.arrayBuffer();
        const bytes = Array.from(new Uint8Array(buffer));
        const stagedPath = await stageComposeAttachment(file.name, bytes);
        setAttachments((prev) => [...prev, { name: file.name, path: stagedPath }]);
      } catch (err) {
        addToast({ message: extractErrorMessage(err), type: "error" });
      }
    }
  };

  const removeAttachment = async (item: StagedFile) => {
    setAttachments((prev) => prev.filter((a) => a.path !== item.path));
    await cleanupStagedComposeAttachment(item.path).catch(() => {});
  };

  const frozen = undoCountdown !== null || sending;

  return (
    <div className="mobile-compose-modal" role="dialog" aria-modal="true" aria-label={t("compose.title", "Compose")}>
      <header className="mobile-topbar">
        <button
          type="button"
          className="mobile-tap"
          onClick={() => {
            cancelPendingSend();
            onClose();
          }}
          aria-label={t("common.close", "Close")}
          style={{
            display: "inline-flex",
            alignItems: "center",
            justifyContent: "center",
            border: "none",
            background: "transparent",
            color: "var(--color-text-primary)",
          }}
        >
          <X size={22} />
        </button>

        <span style={{ fontSize: 16, fontWeight: 700 }}>
          {composeMode === "reply"
            ? t("messageActions.reply", "Reply")
            : composeMode === "forward"
              ? t("messageActions.forward", "Forward")
              : t("compose.newMessage", "New Message")}
        </span>

        <button
          type="button"
          className="mobile-tap"
          disabled={frozen}
          onClick={handleQueueSend}
          aria-label={t("compose.send", "Send")}
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 6,
            padding: "8px 14px",
            borderRadius: 10,
            border: "none",
            background: "var(--color-accent)",
            color: "#ffffff",
            fontSize: 14,
            fontWeight: 600,
            opacity: frozen ? 0.5 : 1,
          }}
        >
          <Send size={15} />
          {t("compose.send", "Send")}
        </button>
      </header>

      <div className="mobile-scroll" style={{ display: "flex", flexDirection: "column" }}>
        <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "10px 16px", borderBottom: "1px solid var(--color-border)" }}>
          <span style={{ fontSize: 13, color: "var(--color-text-secondary)", width: 44 }}>
            {t("compose.from", "From")}
          </span>
          <select
            value={accountId}
            disabled={frozen}
            onChange={(e) => setAccountId(e.target.value)}
            style={{
              flex: 1,
              border: "none",
              background: "transparent",
              color: "var(--color-text-primary)",
              fontSize: 14,
              outline: "none",
            }}
          >
            {accounts.map((a) => (
              <option key={a.id} value={a.id}>
                {a.email}
              </option>
            ))}
          </select>
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "8px 16px", borderBottom: "1px solid var(--color-border)" }}>
          <span style={{ fontSize: 13, color: "var(--color-text-secondary)", width: 44 }}>
            {t("compose.to", "To")}
          </span>
          <div style={{ flex: 1 }}>
            <ContactAutocomplete
              value={to}
              onChange={setTo}
              accountId={accountId}
              placeholder={t("compose.toPlaceholder", "Recipient email")}
            />
          </div>
          {!showCcBcc && (
            <button
              type="button"
              onClick={() => setShowCcBcc(true)}
              style={{
                border: "none",
                background: "transparent",
                color: "var(--color-text-secondary)",
                fontSize: 12,
                fontWeight: 600,
                padding: "6px 4px",
              }}
            >
              Cc/Bcc
            </button>
          )}
        </div>

        {showCcBcc && (
          <>
            <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "8px 16px", borderBottom: "1px solid var(--color-border)" }}>
              <span style={{ fontSize: 13, color: "var(--color-text-secondary)", width: 44 }}>Cc</span>
              <div style={{ flex: 1 }}>
                <ContactAutocomplete value={cc} onChange={setCc} accountId={accountId} />
              </div>
            </div>
            <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "8px 16px", borderBottom: "1px solid var(--color-border)" }}>
              <span style={{ fontSize: 13, color: "var(--color-text-secondary)", width: 44 }}>Bcc</span>
              <div style={{ flex: 1 }}>
                <ContactAutocomplete value={bcc} onChange={setBcc} accountId={accountId} />
              </div>
            </div>
          </>
        )}

        <div style={{ padding: "10px 16px", borderBottom: "1px solid var(--color-border)" }}>
          <input
            type="text"
            value={subject}
            disabled={frozen}
            onChange={(e) => setSubject(e.target.value)}
            placeholder={t("compose.subject", "Subject")}
            style={{
              width: "100%",
              border: "none",
              background: "transparent",
              color: "var(--color-text-primary)",
              fontSize: 16,
              fontWeight: 600,
              outline: "none",
            }}
          />
        </div>

        {attachments.length > 0 && (
          <div style={{ display: "flex", flexWrap: "wrap", gap: 8, padding: "10px 16px", borderBottom: "1px solid var(--color-border)" }}>
            {attachments.map((item) => (
              <span
                key={item.path}
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 6,
                  padding: "5px 10px",
                  borderRadius: 999,
                  background: "var(--mobile-card)",
                  border: "1px solid var(--color-border)",
                  fontSize: 12,
                }}
              >
                {item.name}
                <button
                  type="button"
                  onClick={() => void removeAttachment(item)}
                  aria-label={`Remove ${item.name}`}
                  style={{ border: "none", background: "transparent", padding: 0, color: "var(--color-text-secondary)" }}
                >
                  <X size={13} />
                </button>
              </span>
            ))}
          </div>
        )}

        <textarea
          value={body}
          disabled={frozen}
          onChange={(e) => setBody(e.target.value)}
          placeholder={t("compose.bodyPlaceholder", "Write your message...")}
          style={{
            flex: 1,
            minHeight: 220,
            padding: 16,
            border: "none",
            background: "transparent",
            color: "var(--color-text-primary)",
            fontFamily: "inherit",
            fontSize: 15,
            lineHeight: 1.6,
            resize: "none",
            outline: "none",
          }}
        />
      </div>

      {undoCountdown !== null && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            padding: "12px 16px",
            background: "#1c1917",
            color: "#ffffff",
            fontSize: 14,
          }}
        >
          <span>{t("compose.sendingIn", `Sending in ${undoCountdown}s...`)}</span>
          <button
            type="button"
            onClick={cancelPendingSend}
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 6,
              padding: "6px 12px",
              borderRadius: 8,
              border: "none",
              background: "var(--color-accent)",
              color: "#ffffff",
              fontSize: 13,
              fontWeight: 600,
            }}
          >
            <Undo2 size={14} />
            {t("compose.undoSend", "Undo")}
          </button>
        </div>
      )}

      <footer
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          padding: "8px 16px calc(8px + var(--sab))",
          borderTop: "1px solid var(--color-border)",
          background: "var(--mobile-bar-bg)",
        }}
      >
        <input
          ref={fileInputRef}
          type="file"
          multiple
          hidden
          onChange={(e) => {
            void handleAttachFiles(e.target.files);
            e.target.value = "";
          }}
        />
        <button
          type="button"
          className="mobile-tap"
          disabled={frozen}
          onClick={() => fileInputRef.current?.click()}
          style={{
            display: "inline-flex",
            alignItems: "center",
            gap: 6,
            border: "none",
            background: "transparent",
            color: "var(--color-text-primary)",
            fontSize: 14,
          }}
        >
          <Paperclip size={18} />
          {t("compose.attach", "Attach")}
        </button>
      </footer>
    </div>
  );
}
