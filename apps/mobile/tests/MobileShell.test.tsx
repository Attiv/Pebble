import { describe, expect, it, vi, beforeEach } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import "@testing-library/jest-dom";

vi.mock("@tauri-apps/api/event", () => ({
  listen: vi.fn(() => Promise.resolve(() => {})),
}));

vi.mock("@tauri-apps/api/core", () => ({
  invoke: vi.fn(async (cmd: string) => {
    switch (cmd) {
      case "list_accounts":
        return [
          {
            id: "acc-1",
            email: "alice@example.com",
            display_name: "Alice",
            provider: "imap",
            color: "#d4714e",
            created_at: 1,
            updated_at: 1,
          },
        ];
      case "list_folders":
        return [
          {
            id: "f-inbox",
            account_id: "acc-1",
            remote_id: "INBOX",
            name: "Inbox",
            folder_type: "folder",
            role: "inbox",
            parent_id: null,
            color: null,
            is_system: true,
            sort_order: 0,
          },
        ];
      case "list_messages":
        return [
          {
            id: "msg-1",
            account_id: "acc-1",
            remote_id: "10",
            subject: "Mobile welcome",
            snippet: "Hello from Pebble Mobile",
            from_address: "bob@example.com",
            from_name: "Bob",
            date: 1700000000,
            is_read: false,
            is_starred: false,
            has_attachments: false,
          },
        ];
      case "get_account_unread_counts":
        return { "acc-1": 1 };
      case "get_mobile_push_permission":
        return "prompt";
      case "request_mobile_push_permission":
        return "granted";
      case "get_push_config":
        return {
          enabled: true,
          server_url: "https://pebble-push.vitta.eu.org",
          device_id: "dev-1",
          platform: "ios",
          registered: true,
          has_push_token: true,
          last_synced_at: 1700000000,
        };
      case "load_auto_backup_config":
        return null;
      case "list_kanban_cards":
        return [];
      default:
        return null;
    }
  }),
}));

import MobileShell from "../src/app/MobileShell";

describe("MobileShell", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it("renders bottom tabs and exposes all desktop settings sections plus APNs/FCM push controls", async () => {
    const qc = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    render(
      <QueryClientProvider client={qc}>
        <MobileShell />
      </QueryClientProvider>,
    );

    const nav = screen.getByRole("navigation");
    expect(nav).toBeInTheDocument();

    const settingsBtn = screen.getByRole("button", { name: /settings|设置/i });
    fireEvent.click(settingsBtn);

    // Every desktop settings section + mobile push must be reachable from the hub
    const expectedSections = [
      "accounts",
      "push",
      "cloudSync",
      "general",
      "appearance",
      "rules",
      "privacy",
      "remoteWrites",
      "ai",
      "translation",
      "proxy",
      "shortcuts",
      "about",
    ];
    for (const id of expectedSections) {
      expect(document.querySelector(`[data-settings-section="${id}"]`)).toBeInTheDocument();
    }

    // Drill into Push Notifications section
    fireEvent.click(document.querySelector('[data-settings-section="push"]')!);
    const allowBtn = await screen.findByRole("button", {
      name: /Allow Notifications|请求通知权限/i,
    });
    expect(allowBtn).toBeInTheDocument();
    fireEvent.click(allowBtn);
    expect(await screen.findByText(/Allowed|已允许/i)).toBeInTheDocument();
    expect(
      await screen.findByRole("button", {
        name: /Unregister Push & Delete Cloud Credentials|注销推送并清除云端凭据/i,
      }),
    ).toBeInTheDocument();

    // Return to Settings hub and drill into Settings Backup (CloudSyncTab)
    fireEvent.click(screen.getByRole("button", { name: /^(back|返回)$/i }));
    fireEvent.click(document.querySelector('[data-settings-section="cloudSync"]')!);
    expect((await screen.findAllByText(/WebDAV/i)).length).toBeGreaterThan(0);
  });
});
