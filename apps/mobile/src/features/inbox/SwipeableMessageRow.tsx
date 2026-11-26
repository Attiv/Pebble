import { useRef, useState } from "react";
import { Archive, Mail, MailOpen, Paperclip, Star, Trash2 } from "lucide-react";
import type { MessageSummary } from "@pebble/shared/api";
import { AccountBadge } from "@pebble/shared/components";
import type { AccountBadgeInfo } from "@pebble/shared/lib";

interface Props {
  message: MessageSummary;
  accountBadge?: AccountBadgeInfo;
  selected?: boolean;
  batchMode?: boolean;
  onOpen: (messageId: string) => void;
  onToggleSelect?: (messageId: string) => void;
  onLongPress?: (messageId: string) => void;
  onArchive: (messageId: string) => void;
  onDelete: (messageId: string) => void;
  onToggleRead: (messageId: string, nextRead: boolean) => void;
  onToggleStar: (messageId: string, nextStarred: boolean) => void;
}

const SWIPE_THRESHOLD = 76;
const MAX_SWIPE = 112;

function formatShortDate(ts: number): string {
  if (!ts) return "";
  const d = new Date(ts * 1000);
  const now = new Date();
  if (
    d.getFullYear() === now.getFullYear() &&
    d.getMonth() === now.getMonth() &&
    d.getDate() === now.getDate()
  ) {
    return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  }
  return d.toLocaleDateString([], { month: "short", day: "numeric" });
}

export default function SwipeableMessageRow({
  message,
  accountBadge,
  selected = false,
  batchMode = false,
  onOpen,
  onToggleSelect,
  onLongPress,
  onArchive,
  onDelete,
  onToggleRead,
  onToggleStar,
}: Props) {
  const [offsetX, setOffsetX] = useState(0);
  const [dragging, setDragging] = useState(false);
  const touchStart = useRef<{ x: number; y: number; locked: "h" | "v" | null } | null>(null);
  const longPressTimer = useRef<number | null>(null);

  const clearLongPress = () => {
    if (longPressTimer.current !== null) {
      window.clearTimeout(longPressTimer.current);
      longPressTimer.current = null;
    }
  };

  const handleTouchStart = (e: React.TouchEvent) => {
    if (batchMode || e.touches.length !== 1) return;
    const t = e.touches[0];
    touchStart.current = { x: t.clientX, y: t.clientY, locked: null };
    clearLongPress();
    if (onLongPress) {
      longPressTimer.current = window.setTimeout(() => {
        onLongPress(message.id);
        touchStart.current = null;
      }, 450);
    }
  };

  const handleTouchMove = (e: React.TouchEvent) => {
    const start = touchStart.current;
    if (!start || e.touches.length !== 1) return;
    const t = e.touches[0];
    const dx = t.clientX - start.x;
    const dy = t.clientY - start.y;

    if (Math.abs(dx) > 8 || Math.abs(dy) > 8) {
      clearLongPress();
    }
    if (!start.locked) {
      if (Math.abs(dx) > 12 && Math.abs(dx) > Math.abs(dy) * 1.4) {
        start.locked = "h";
        setDragging(true);
      } else if (Math.abs(dy) > 12) {
        start.locked = "v";
      }
    }
    if (start.locked === "h") {
      // Apply soft resistance past threshold
      const clamped = Math.max(-MAX_SWIPE, Math.min(MAX_SWIPE, dx));
      setOffsetX(clamped);
    }
  };

  const handleTouchEnd = () => {
    clearLongPress();
    if (touchStart.current?.locked === "h") {
      if (offsetX >= SWIPE_THRESHOLD) {
        onArchive(message.id);
      } else if (offsetX <= -SWIPE_THRESHOLD) {
        onDelete(message.id);
      }
    }
    touchStart.current = null;
    setDragging(false);
    setOffsetX(0);
  };

  const sender = message.from_name?.trim() || message.from_address || "(Unknown)";
  const showRightAction = offsetX > 8;
  const showLeftAction = offsetX < -8;

  return (
    <div
      style={{
        position: "relative",
        overflow: "hidden",
        borderBottom: "1px solid var(--color-border)",
      }}
    >
      {/* Revealed gesture backdrop */}
      <div
        aria-hidden="true"
        style={{
          position: "absolute",
          inset: 0,
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          padding: "0 20px",
          background: showRightAction
            ? "#16a34a"
            : showLeftAction
              ? "#dc2626"
              : "transparent",
          color: "#ffffff",
        }}
      >
        <span style={{ opacity: showRightAction ? 1 : 0, display: "flex", alignItems: "center", gap: 6, fontSize: 13, fontWeight: 600 }}>
          <Archive size={18} />
        </span>
        <span style={{ opacity: showLeftAction ? 1 : 0, display: "flex", alignItems: "center", gap: 6, fontSize: 13, fontWeight: 600 }}>
          <Trash2 size={18} />
        </span>
      </div>

      {/* Foreground message row (direct manipulation: 0ms during drag, smooth snap on release) */}
      <div
        role="button"
        tabIndex={0}
        onClick={() => {
          if (batchMode && onToggleSelect) {
            onToggleSelect(message.id);
          } else {
            onOpen(message.id);
          }
        }}
        onKeyDown={(e) => {
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            if (batchMode && onToggleSelect) onToggleSelect(message.id);
            else onOpen(message.id);
          }
        }}
        onTouchStart={handleTouchStart}
        onTouchMove={handleTouchMove}
        onTouchEnd={handleTouchEnd}
        onTouchCancel={handleTouchEnd}
        style={{
          position: "relative",
          display: "flex",
          alignItems: "flex-start",
          gap: 12,
          padding: "13px 16px",
          background: selected ? "var(--color-sidebar-active)" : "var(--mobile-surface)",
          transform: `translate3d(${offsetX}px, 0, 0)`,
          transition: dragging ? "none" : "transform 220ms cubic-bezier(0.22, 1, 0.36, 1)",
          touchAction: "pan-y",
        }}
      >
        {/* Unread dot or selection indicator */}
        <div
          style={{
            width: 10,
            paddingTop: 6,
            display: "flex",
            justifyContent: "center",
            flexShrink: 0,
          }}
        >
          {batchMode ? (
            <input
              type="checkbox"
              checked={selected}
              onChange={() => onToggleSelect?.(message.id)}
              onClick={(e) => e.stopPropagation()}
              aria-label={sender}
              style={{ width: 16, height: 16, margin: 0 }}
            />
          ) : !message.is_read ? (
            <span
              style={{
                width: 8,
                height: 8,
                borderRadius: "50%",
                background: "var(--color-accent)",
              }}
            />
          ) : null}
        </div>

        <div style={{ flex: 1, minWidth: 0 }}>
          <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
            <div style={{ display: "flex", alignItems: "center", gap: 6, minWidth: 0 }}>
              {accountBadge && <AccountBadge badge={accountBadge} />}
              <span
                style={{
                  fontSize: 15,
                  fontWeight: message.is_read ? 500 : 700,
                  color: "var(--color-text-primary)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {sender}
              </span>
            </div>
            <span
              style={{
                fontSize: 12,
                color: message.is_read ? "var(--color-text-secondary)" : "var(--color-accent)",
                fontWeight: message.is_read ? 400 : 600,
                flexShrink: 0,
              }}
            >
              {formatShortDate(message.date)}
            </span>
          </div>

          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 6,
              marginTop: 2,
            }}
          >
            <span
              style={{
                fontSize: 14,
                fontWeight: message.is_read ? 400 : 600,
                color: "var(--color-text-primary)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {message.subject || "(No subject)"}
            </span>
            <span style={{ display: "inline-flex", alignItems: "center", gap: 4, flexShrink: 0 }}>
              {message.has_attachments && (
                <Paperclip size={13} color="var(--color-text-secondary)" />
              )}
              <button
                type="button"
                aria-label={message.is_read ? "Mark unread" : "Mark read"}
                onClick={(e) => {
                  e.stopPropagation();
                  onToggleRead(message.id, !message.is_read);
                }}
                style={{
                  border: "none",
                  background: "transparent",
                  padding: 4,
                  color: "var(--color-text-secondary)",
                }}
              >
                {message.is_read ? <MailOpen size={14} /> : <Mail size={14} />}
              </button>
              <button
                type="button"
                aria-label={message.is_starred ? "Unstar" : "Star"}
                onClick={(e) => {
                  e.stopPropagation();
                  onToggleStar(message.id, !message.is_starred);
                }}
                style={{
                  border: "none",
                  background: "transparent",
                  padding: 4,
                  color: message.is_starred ? "#eab308" : "var(--color-text-secondary)",
                }}
              >
                <Star size={15} fill={message.is_starred ? "#eab308" : "none"} />
              </button>
            </span>
          </div>

          {message.snippet && (
            <p
              style={{
                margin: "3px 0 0",
                fontSize: 13,
                lineHeight: 1.38,
                color: "var(--color-text-secondary)",
                display: "-webkit-box",
                WebkitLineClamp: 2,
                WebkitBoxOrient: "vertical",
                overflow: "hidden",
              }}
            >
              {message.snippet}
            </p>
          )}
        </div>
      </div>
    </div>
  );
}
