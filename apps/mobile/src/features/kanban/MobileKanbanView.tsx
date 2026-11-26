import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { ArrowRight, CheckCircle2, Circle, Clock, Trash2 } from "lucide-react";
import { getMessagesBatch, moveToKanban, removeFromKanban } from "@pebble/shared/api";
import type { KanbanColumnType, Message } from "@pebble/shared/api";
import { extractErrorMessage } from "@pebble/shared/lib";
import { useKanbanStore, useMailStore, useToastStore } from "@pebble/shared/stores";

const COLUMNS: Array<{ id: KanbanColumnType; labelKey: string; fallback: string }> = [
  { id: "todo", labelKey: "kanban.todo", fallback: "Todo" },
  { id: "waiting", labelKey: "kanban.waiting", fallback: "Waiting" },
  { id: "done", labelKey: "kanban.done", fallback: "Done" },
];

export default function MobileKanbanView() {
  const { t } = useTranslation();
  const addToast = useToastStore((s) => s.addToast);
  const activeAccountId = useMailStore((s) => s.activeAccountId);
  const setSelectedMessage = useMailStore((s) => s.setSelectedMessage);
  const cards = useKanbanStore((s) => s.cards);
  const fetchCards = useKanbanStore((s) => s.fetchCards);

  const [activeColumn, setActiveColumn] = useState<KanbanColumnType>("todo");
  const [messagesById, setMessagesById] = useState<Record<string, Message>>({});

  useEffect(() => {
    void fetchCards(activeAccountId ?? undefined);
  }, [activeAccountId, fetchCards]);

  useEffect(() => {
    const ids = cards.map((c) => c.message_id);
    if (ids.length === 0) {
      setMessagesById({});
      return;
    }
    void getMessagesBatch(ids)
      .then((list) => {
        const next: Record<string, Message> = {};
        for (const m of list) next[m.id] = m;
        setMessagesById(next);
      })
      .catch(() => {});
  }, [cards]);

  const visibleCards = cards.filter((c) => c.column === activeColumn);

  const nextColumnOf = (col: KanbanColumnType): KanbanColumnType => {
    if (col === "todo") return "waiting";
    if (col === "waiting") return "done";
    return "todo";
  };

  const handleMove = async (messageId: string, target: KanbanColumnType) => {
    try {
      await moveToKanban(messageId, target);
      await fetchCards(activeAccountId ?? undefined);
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  const handleRemove = async (messageId: string) => {
    try {
      await removeFromKanban(messageId);
      await fetchCards(activeAccountId ?? undefined);
    } catch (err) {
      addToast({ message: extractErrorMessage(err), type: "error" });
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%", minHeight: 0 }}>
      <header className="mobile-topbar">
        <span style={{ fontSize: 18, fontWeight: 700 }}>{t("sidebar.kanban", "Board")}</span>
      </header>

      <div style={{ padding: "10px 14px", borderBottom: "1px solid var(--color-border)" }}>
        <div
          role="tablist"
          style={{
            display: "grid",
            gridTemplateColumns: "repeat(3, minmax(0, 1fr))",
            gap: 4,
            padding: 4,
            borderRadius: 12,
            background: "var(--mobile-card)",
          }}
        >
          {COLUMNS.map((col) => {
            const count = cards.filter((c) => c.column === col.id).length;
            const selected = activeColumn === col.id;
            return (
              <button
                key={col.id}
                type="button"
                role="tab"
                aria-selected={selected}
                className="mobile-tap"
                onClick={() => setActiveColumn(col.id)}
                style={{
                  minHeight: 38,
                  borderRadius: 9,
                  border: "none",
                  background: selected ? "var(--mobile-surface)" : "transparent",
                  color: selected ? "var(--color-accent)" : "var(--color-text-secondary)",
                  fontSize: 13,
                  fontWeight: selected ? 700 : 500,
                  boxShadow: selected ? "0 1px 4px rgba(0,0,0,0.08)" : "none",
                }}
              >
                {t(col.labelKey, col.fallback)} ({count})
              </button>
            );
          })}
        </div>
      </div>

      <div className="mobile-scroll" style={{ padding: "12px 14px", display: "flex", flexDirection: "column", gap: 10 }}>
        {visibleCards.length === 0 ? (
          <div style={{ textAlign: "center", paddingTop: 64, color: "var(--color-text-secondary)", fontSize: 14 }}>
            {activeColumn === "todo" ? (
              <Circle size={30} style={{ margin: "0 auto 8px", display: "block" }} />
            ) : activeColumn === "waiting" ? (
              <Clock size={30} style={{ margin: "0 auto 8px", display: "block" }} />
            ) : (
              <CheckCircle2 size={30} style={{ margin: "0 auto 8px", display: "block" }} />
            )}
            {t("kanban.emptyColumn", "No cards in this column")}
          </div>
        ) : (
          visibleCards.map((card) => {
            const msg = messagesById[card.message_id];
            const nextCol = nextColumnOf(card.column);
            return (
              <div
                key={card.message_id}
                style={{
                  borderRadius: 14,
                  border: "1px solid var(--color-border)",
                  background: "var(--mobile-card)",
                  padding: "12px 14px",
                  display: "flex",
                  flexDirection: "column",
                  gap: 8,
                }}
              >
                <button
                  type="button"
                  onClick={() => setSelectedMessage(card.message_id)}
                  style={{
                    border: "none",
                    background: "transparent",
                    padding: 0,
                    textAlign: "left",
                    color: "var(--color-text-primary)",
                  }}
                >
                  <div style={{ fontSize: 15, fontWeight: 600 }}>
                    {msg?.subject || card.message_id}
                  </div>
                  <div style={{ fontSize: 13, color: "var(--color-text-secondary)", marginTop: 2 }}>
                    {msg ? msg.from_name || msg.from_address : ""}
                  </div>
                </button>
                <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", paddingTop: 4 }}>
                  <button
                    type="button"
                    className="mobile-tap"
                    onClick={() => void handleMove(card.message_id, nextCol)}
                    style={{
                      display: "inline-flex",
                      alignItems: "center",
                      gap: 5,
                      padding: "6px 10px",
                      borderRadius: 8,
                      border: "1px solid var(--color-border)",
                      background: "var(--mobile-surface)",
                      color: "var(--color-text-primary)",
                      fontSize: 12,
                      fontWeight: 600,
                      minHeight: 34,
                    }}
                  >
                    <ArrowRight size={13} />
                    {t(`kanban.${nextCol}`, nextCol)}
                  </button>
                  <button
                    type="button"
                    className="mobile-tap"
                    aria-label={t("kanban.remove", "Remove from board")}
                    onClick={() => void handleRemove(card.message_id)}
                    style={{
                      border: "none",
                      background: "transparent",
                      color: "var(--color-text-secondary)",
                      minHeight: 34,
                      minWidth: 34,
                    }}
                  >
                    <Trash2 size={15} />
                  </button>
                </div>
              </div>
            );
          })
        )}
      </div>
    </div>
  );
}
