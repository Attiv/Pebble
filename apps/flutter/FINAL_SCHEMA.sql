-- Pebble final schema snapshot (Dart core rewrite, P0)
-- Produced by running pebble-store migrations on a fresh database (2026-12-05, dump_schema example).
-- PRAGMA user_version = 20;
-- Dart side contract: opening an existing profile DB only verifies user_version == 20 and never re-runs migrations;
-- creating a new profile executes this DDL verbatim (21 tables, 18 indexes, 5 triggers) and stamps user_version = 20.
CREATE TABLE accounts (
    id TEXT PRIMARY KEY,
    email TEXT NOT NULL,
    display_name TEXT NOT NULL DEFAULT '',
    color TEXT,
    provider TEXT NOT NULL CHECK(provider IN ('imap', 'pop3', 'gmail', 'outlook')),
    auth_data BLOB,
    sync_state TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
, account_label TEXT, provider_display_name TEXT, oauth_subject TEXT);
CREATE TABLE ai_config (
                 id TEXT PRIMARY KEY DEFAULT 'active',
                 provider_type TEXT NOT NULL CHECK(provider_type IN ('openai_compatible', 'generic')),
                 config TEXT NOT NULL DEFAULT '{}',
                 is_enabled INTEGER NOT NULL DEFAULT 1,
                 created_at INTEGER NOT NULL,
                 updated_at INTEGER NOT NULL
             );
CREATE TABLE attachments (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    filename TEXT NOT NULL DEFAULT '',
    mime_type TEXT NOT NULL DEFAULT '',
    size INTEGER NOT NULL DEFAULT 0,
    local_path TEXT,
    content_id TEXT,
    is_inline INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE contact_emails (
                 id TEXT PRIMARY KEY,
                 contact_id TEXT NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
                 address TEXT NOT NULL,
                 normalized_address TEXT NOT NULL COLLATE NOCASE,
                 label TEXT NOT NULL DEFAULT 'other'
                     CHECK(label IN ('work', 'personal', 'other')),
                 is_primary INTEGER NOT NULL DEFAULT 0 CHECK(is_primary IN (0, 1)),
                 created_at INTEGER NOT NULL,
                 UNIQUE(normalized_address)
             );
CREATE TABLE contact_suggestion_suppressions (
                 normalized_address TEXT PRIMARY KEY COLLATE NOCASE,
                 created_at INTEGER NOT NULL
             );
CREATE TABLE contacts (
                 id TEXT PRIMARY KEY,
                 display_name TEXT NOT NULL DEFAULT '',
                 notes TEXT NOT NULL DEFAULT '',
                 is_favorite INTEGER NOT NULL DEFAULT 0 CHECK(is_favorite IN (0, 1)),
                 created_at INTEGER NOT NULL,
                 updated_at INTEGER NOT NULL
             );
CREATE TABLE folder_sync_state (
                 account_id TEXT NOT NULL,
                 folder_id TEXT NOT NULL,
                 state TEXT NOT NULL,
                 updated_at INTEGER NOT NULL,
                 PRIMARY KEY (account_id, folder_id),
                 FOREIGN KEY(account_id) REFERENCES accounts(id) ON DELETE CASCADE,
                 FOREIGN KEY(folder_id) REFERENCES folders(id) ON DELETE CASCADE
             );
CREATE TABLE folders (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    remote_id TEXT NOT NULL,
    name TEXT NOT NULL,
    folder_type TEXT NOT NULL CHECK(folder_type IN ('folder', 'label', 'category')),
    role TEXT CHECK(role IN ('inbox', 'sent', 'drafts', 'trash', 'archive', 'spam')),
    parent_id TEXT,
    color TEXT,
    is_system INTEGER NOT NULL DEFAULT 0,
    sort_order INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE kanban_cards (
    message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
    column_name TEXT NOT NULL CHECK(column_name IN ('todo', 'waiting', 'done')),
    position INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE labels (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    color TEXT NOT NULL DEFAULT '#808080',
    is_system INTEGER NOT NULL DEFAULT 0,
    rule_id TEXT
);
CREATE TABLE message_folders (
    message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    folder_id TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
    PRIMARY KEY (message_id, folder_id)
);
CREATE TABLE message_labels (
    message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    label_id TEXT NOT NULL REFERENCES labels(id) ON DELETE CASCADE,
    PRIMARY KEY (message_id, label_id)
);
CREATE TABLE messages (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    remote_id TEXT NOT NULL,
    message_id_header TEXT,
    in_reply_to TEXT,
    references_header TEXT,
    thread_id TEXT,
    subject TEXT NOT NULL DEFAULT '',
    snippet TEXT NOT NULL DEFAULT '',
    from_address TEXT NOT NULL DEFAULT '',
    from_name TEXT NOT NULL DEFAULT '',
    to_list TEXT NOT NULL DEFAULT '[]',
    cc_list TEXT NOT NULL DEFAULT '[]',
    bcc_list TEXT NOT NULL DEFAULT '[]',
    body_text TEXT NOT NULL DEFAULT '',
    body_html_raw TEXT NOT NULL DEFAULT '',
    has_attachments INTEGER NOT NULL DEFAULT 0,
    is_read INTEGER NOT NULL DEFAULT 0,
    is_starred INTEGER NOT NULL DEFAULT 0,
    is_draft INTEGER NOT NULL DEFAULT 0,
    date INTEGER NOT NULL,
    raw_headers TEXT,
    remote_version TEXT,
    is_deleted INTEGER NOT NULL DEFAULT 0,
    deleted_at INTEGER,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE pending_mail_ops (
                 id TEXT PRIMARY KEY,
                 account_id TEXT NOT NULL,
                 message_id TEXT NOT NULL,
                 op_type TEXT NOT NULL,
                 payload_json TEXT NOT NULL,
                 status TEXT NOT NULL CHECK(status IN ('pending', 'in_progress', 'failed', 'done')),
                 attempts INTEGER NOT NULL DEFAULT 0,
                 last_error TEXT,
                 created_at INTEGER NOT NULL,
                 updated_at INTEGER NOT NULL
             , next_retry_at INTEGER);
CREATE TABLE rules (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    conditions TEXT NOT NULL DEFAULT '{}',
    actions TEXT NOT NULL DEFAULT '[]',
    is_enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE search_pending (
                 message_id TEXT PRIMARY KEY,
                 operation TEXT NOT NULL CHECK(operation IN ('index', 'remove')),
                 created_at INTEGER NOT NULL
             );
CREATE TABLE secure_user_data (
                 key TEXT PRIMARY KEY,
                 value BLOB NOT NULL,
                 updated_at INTEGER NOT NULL
             );
CREATE TABLE snoozed_messages (
    message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
    snoozed_at INTEGER NOT NULL,
    unsnoozed_at INTEGER NOT NULL,
    return_to TEXT NOT NULL DEFAULT 'inbox'
);
CREATE TABLE sync_failures (
                 account_id TEXT NOT NULL,
                 folder_id TEXT NOT NULL,
                 remote_id TEXT NOT NULL,
                 provider TEXT NOT NULL,
                 reason TEXT NOT NULL,
                 attempts INTEGER NOT NULL DEFAULT 1,
                 updated_at INTEGER NOT NULL,
                 PRIMARY KEY (account_id, folder_id, remote_id),
                 FOREIGN KEY(account_id) REFERENCES accounts(id) ON DELETE CASCADE,
                 FOREIGN KEY(folder_id) REFERENCES folders(id) ON DELETE CASCADE
             );
CREATE TABLE translate_config (
    id TEXT PRIMARY KEY DEFAULT 'active',
    provider_type TEXT NOT NULL CHECK(provider_type IN ('deeplx', 'deepl', 'generic_api', 'llm')),
    config TEXT NOT NULL DEFAULT '{}',
    is_enabled INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE trusted_senders (
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    email TEXT NOT NULL,
    trust_type TEXT NOT NULL CHECK(trust_type IN ('images', 'all')),
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, email)
);
CREATE INDEX idx_attachments_message ON attachments(message_id);
CREATE INDEX idx_contact_emails_contact
                 ON contact_emails(contact_id);
CREATE UNIQUE INDEX idx_contact_emails_one_primary
                 ON contact_emails(contact_id) WHERE is_primary = 1;
CREATE INDEX idx_folders_account ON folders(account_id);
CREATE UNIQUE INDEX idx_folders_account_remote ON folders(account_id, remote_id);
CREATE INDEX idx_message_folders_folder_id ON message_folders(folder_id);
CREATE INDEX idx_messages_account ON messages(account_id);
CREATE INDEX idx_messages_account_remote
                   ON messages(account_id, remote_id);
CREATE INDEX idx_messages_account_starred ON messages(account_id, is_starred) WHERE is_starred = 1 AND is_deleted = 0;
CREATE INDEX idx_messages_date ON messages(date);
CREATE INDEX idx_messages_message_id_header ON messages(message_id_header);
CREATE INDEX idx_messages_thread ON messages(thread_id);
CREATE INDEX idx_messages_thread_date ON messages(thread_id, date) WHERE thread_id IS NOT NULL AND is_deleted = 0;
CREATE INDEX idx_mf_folder_message ON message_folders(folder_id, message_id);
CREATE INDEX idx_pending_mail_ops_account_status
                 ON pending_mail_ops(account_id, status, updated_at);
CREATE INDEX idx_pending_mail_ops_retry
                 ON pending_mail_ops(status, next_retry_at, updated_at);
CREATE INDEX idx_snoozed_unsnoozed_at ON snoozed_messages(unsnoozed_at);
CREATE INDEX idx_sync_failures_folder
                 ON sync_failures(account_id, folder_id);
CREATE TRIGGER trg_message_folders_imap_uid_unique_insert
                     BEFORE INSERT ON message_folders
                     WHEN COALESCE((
                              SELECT account.provider
                              FROM messages message
                              JOIN accounts account ON account.id = message.account_id
                              WHERE message.id = NEW.message_id
                          ), '') = 'imap'
                      AND COALESCE((SELECT is_deleted FROM messages WHERE id = NEW.message_id), 1) = 0
                      AND COALESCE((SELECT remote_id FROM messages WHERE id = NEW.message_id), '') != ''
                      AND EXISTS (
                          SELECT 1
                          FROM message_folders relation
                          JOIN messages existing ON existing.id = relation.message_id
                          WHERE relation.folder_id = NEW.folder_id
                            AND existing.id != NEW.message_id
                            AND existing.is_deleted = 0
                            AND existing.account_id = (SELECT account_id FROM messages WHERE id = NEW.message_id)
                            AND existing.remote_id = (SELECT remote_id FROM messages WHERE id = NEW.message_id)
                      )
                     BEGIN
                         SELECT RAISE(ABORT, 'duplicate live IMAP UID in folder');
                     END;
CREATE TRIGGER trg_message_folders_imap_uid_unique_update
                     BEFORE UPDATE OF message_id, folder_id ON message_folders
                     WHEN COALESCE((
                              SELECT account.provider
                              FROM messages message
                              JOIN accounts account ON account.id = message.account_id
                              WHERE message.id = NEW.message_id
                          ), '') = 'imap'
                      AND COALESCE((SELECT is_deleted FROM messages WHERE id = NEW.message_id), 1) = 0
                      AND COALESCE((SELECT remote_id FROM messages WHERE id = NEW.message_id), '') != ''
                      AND EXISTS (
                          SELECT 1
                          FROM message_folders relation
                          JOIN messages existing ON existing.id = relation.message_id
                          WHERE relation.folder_id = NEW.folder_id
                            AND existing.id != NEW.message_id
                            AND existing.is_deleted = 0
                            AND existing.account_id = (SELECT account_id FROM messages WHERE id = NEW.message_id)
                            AND existing.remote_id = (SELECT remote_id FROM messages WHERE id = NEW.message_id)
                      )
                     BEGIN
                         SELECT RAISE(ABORT, 'duplicate live IMAP UID in folder');
                     END;
CREATE TRIGGER trg_messages_imap_uid_unique_update
                     BEFORE UPDATE OF account_id, remote_id, is_deleted ON messages
                     WHEN NEW.is_deleted = 0
                      AND NEW.remote_id != ''
                      AND COALESCE((SELECT provider FROM accounts WHERE id = NEW.account_id), '') = 'imap'
                      AND EXISTS (
                          SELECT 1
                          FROM message_folders own_relation
                          JOIN message_folders other_relation
                            ON other_relation.folder_id = own_relation.folder_id
                           AND other_relation.message_id != OLD.id
                          JOIN messages existing ON existing.id = other_relation.message_id
                          WHERE own_relation.message_id = OLD.id
                            AND existing.is_deleted = 0
                            AND existing.account_id = NEW.account_id
                            AND existing.remote_id = NEW.remote_id
                      )
                     BEGIN
                         SELECT RAISE(ABORT, 'duplicate live IMAP UID in folder');
                     END;
CREATE TRIGGER trg_messages_non_imap_remote_unique_insert
                     BEFORE INSERT ON messages
                     WHEN NEW.is_deleted = 0
                      AND NEW.remote_id != ''
                      AND COALESCE((SELECT provider FROM accounts WHERE id = NEW.account_id), '') != 'imap'
                      AND EXISTS (
                          SELECT 1 FROM messages existing
                          WHERE existing.account_id = NEW.account_id
                            AND existing.remote_id = NEW.remote_id
                            AND existing.is_deleted = 0
                      )
                     BEGIN
                         SELECT RAISE(ABORT, 'duplicate live non-IMAP remote_id');
                     END;
CREATE TRIGGER trg_messages_non_imap_remote_unique_update
                     BEFORE UPDATE OF account_id, remote_id, is_deleted ON messages
                     WHEN NEW.is_deleted = 0
                      AND NEW.remote_id != ''
                      AND COALESCE((SELECT provider FROM accounts WHERE id = NEW.account_id), '') != 'imap'
                      AND EXISTS (
                          SELECT 1 FROM messages existing
                          WHERE existing.id != OLD.id
                            AND existing.account_id = NEW.account_id
                            AND existing.remote_id = NEW.remote_id
                            AND existing.is_deleted = 0
                      )
                     BEGIN
                         SELECT RAISE(ABORT, 'duplicate live non-IMAP remote_id');
                     END;
