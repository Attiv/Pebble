import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { Search as SearchIcon, X } from "lucide-react";
import { searchMessages } from "@pebble/shared/api";
import type { SearchHit } from "@pebble/shared/api";
import { useMailStore } from "@pebble/shared/stores";

export default function MobileSearchView() {
  const { t } = useTranslation();
  const activeAccountId = useMailStore((s) => s.activeAccountId);
  const setSelectedMessage = useMailStore((s) => s.setSelectedMessage);

  const [query, setQuery] = useState("");
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [loading, setLoading] = useState(false);

  useEffect(() => {
    const trimmed = query.trim();
    if (!trimmed) {
      setHits([]);
      return;
    }
    let cancelled = false;
    const timer = window.setTimeout(() => {
      setLoading(true);
      void searchMessages(trimmed, 50, activeAccountId ?? undefined)
        .then((res) => {
          if (!cancelled) setHits(res);
        })
        .catch(() => {
          if (!cancelled) setHits([]);
        })
        .finally(() => {
          if (!cancelled) setLoading(false);
        });
    }, 220);

    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [query, activeAccountId]);

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%", minHeight: 0 }}>
      <header className="mobile-topbar">
        <div
          style={{
            flex: 1,
            display: "flex",
            alignItems: "center",
            gap: 8,
            padding: "8px 12px",
            borderRadius: 12,
            background: "var(--mobile-surface)",
            border: "1px solid var(--color-border)",
          }}
        >
          <SearchIcon size={17} color="var(--color-text-secondary)" />
          <input
            type="search"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder={t("search.placeholder", "Search messages...")}
            style={{
              flex: 1,
              border: "none",
              background: "transparent",
              color: "var(--color-text-primary)",
              fontSize: 15,
              outline: "none",
            }}
          />
          {query && (
            <button
              type="button"
              onClick={() => setQuery("")}
              aria-label={t("common.clear", "Clear")}
              style={{ border: "none", background: "transparent", padding: 2, color: "var(--color-text-secondary)" }}
            >
              <X size={16} />
            </button>
          )}
        </div>
      </header>

      <div className="mobile-scroll">
        {loading ? (
          <div style={{ padding: 24, textAlign: "center", color: "var(--color-text-secondary)", fontSize: 14 }}>
            {t("common.loading", "Searching...")}
          </div>
        ) : query.trim() && hits.length === 0 ? (
          <div style={{ padding: 48, textAlign: "center", color: "var(--color-text-secondary)", fontSize: 14 }}>
            {t("search.noResults", "No matching messages")}
          </div>
        ) : (
          hits.map((hit) => (
            <button
              key={hit.message_id}
              type="button"
              onClick={() => setSelectedMessage(hit.message_id)}
              style={{
                width: "100%",
                padding: "13px 16px",
                border: "none",
                borderBottom: "1px solid var(--color-border)",
                background: "transparent",
                textAlign: "left",
                color: "var(--color-text-primary)",
              }}
            >
              <div style={{ fontSize: 14, fontWeight: 700 }}>{hit.from_address || "(Unknown)"}</div>
              <div style={{ fontSize: 14, fontWeight: 500, marginTop: 2 }}>{hit.subject || "(No subject)"}</div>
              {hit.snippet && (
                <div style={{ fontSize: 13, color: "var(--color-text-secondary)", marginTop: 3 }}>
                  {hit.snippet}
                </div>
              )}
            </button>
          ))
        )}
      </div>
    </div>
  );
}
