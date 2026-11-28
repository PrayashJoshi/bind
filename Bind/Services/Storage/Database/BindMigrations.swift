import Foundation
import GRDB

/// Append-only schema history. Never edit a shipped migration; add a new one.
nonisolated enum BindMigrations {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_library") { db in
            try db.execute(sql: """
                CREATE TABLE app_meta (
                  key TEXT PRIMARY KEY NOT NULL,
                  value TEXT
                );

                CREATE TABLE folder (
                  id TEXT PRIMARY KEY NOT NULL,
                  name TEXT NOT NULL,
                  parent_folder_id TEXT,
                  rank INTEGER NOT NULL DEFAULT 0,
                  is_default INTEGER NOT NULL DEFAULT 0,
                  created_at TEXT NOT NULL,
                  updated_at TEXT NOT NULL
                );
                CREATE INDEX folder_parent ON folder(parent_folder_id);

                CREATE TABLE document (
                  id TEXT PRIMARY KEY NOT NULL,
                  name TEXT NOT NULL,
                  document_kind TEXT NOT NULL,
                  created_at TEXT NOT NULL,
                  updated_at TEXT NOT NULL,
                  visited_at TEXT NOT NULL,
                  rank INTEGER NOT NULL DEFAULT 0,
                  in_trash INTEGER NOT NULL DEFAULT 0,
                  file_path TEXT,
                  folder_id TEXT
                );
                CREATE INDEX document_folder ON document(folder_id, in_trash);
                CREATE INDEX document_updated ON document(updated_at);

                CREATE TABLE linked_folder (
                  id TEXT PRIMARY KEY NOT NULL,
                  name TEXT NOT NULL,
                  url_string TEXT,
                  bookmark_data BLOB NOT NULL,
                  rank INTEGER NOT NULL DEFAULT 0,
                  created_at TEXT NOT NULL,
                  updated_at TEXT NOT NULL
                );

                CREATE TABLE checkpoint (
                  id TEXT PRIMARY KEY NOT NULL,
                  document_id TEXT NOT NULL,
                  source TEXT NOT NULL DEFAULT 'user',
                  created_at TEXT NOT NULL,
                  description_text TEXT
                );
                CREATE INDEX checkpoint_document ON checkpoint(document_id, created_at);
                """)
        }

        migrator.registerMigration("v2_sources") { db in
            try db.execute(sql: """
                CREATE TABLE source (
                  id TEXT PRIMARY KEY NOT NULL,
                  storage TEXT NOT NULL CHECK (storage IN ('managed','linked','web')),
                  kind TEXT NOT NULL,
                  is_directory INTEGER NOT NULL DEFAULT 0,
                  name TEXT NOT NULL,
                  ext TEXT,
                  folder_id TEXT,
                  linked_folder_id TEXT REFERENCES linked_folder(id) ON DELETE CASCADE,
                  rel_path TEXT,
                  parent_rel_path TEXT,
                  url TEXT,
                  file_id INTEGER,
                  document_id INTEGER,
                  size INTEGER,
                  mtime TEXT,
                  quick_hash TEXT,
                  state TEXT NOT NULL DEFAULT 'present' CHECK (state IN ('present','missing','trashed')),
                  rank INTEGER NOT NULL DEFAULT 0,
                  created_at TEXT NOT NULL,
                  updated_at TEXT NOT NULL,
                  last_opened_at TEXT,
                  UNIQUE (linked_folder_id, rel_path)
                );
                CREATE INDEX source_linked_parent ON source(linked_folder_id, parent_rel_path, state);
                CREATE INDEX source_managed_folder ON source(folder_id, state) WHERE storage = 'managed';
                CREATE INDEX source_opened ON source(last_opened_at) WHERE last_opened_at IS NOT NULL;
                CREATE INDEX source_file_id ON source(file_id) WHERE file_id IS NOT NULL;
                CREATE INDEX source_quick_hash ON source(quick_hash) WHERE quick_hash IS NOT NULL;

                INSERT INTO source (id, storage, kind, is_directory, name, ext, folder_id, state, rank,
                                    created_at, updated_at, last_opened_at)
                SELECT id, 'managed', document_kind, 0, name,
                       CASE document_kind
                         WHEN 'markdown' THEN 'md' WHEN 'text' THEN 'txt' WHEN 'pdf' THEN 'pdf'
                         WHEN 'html' THEN 'html' WHEN 'excalidraw' THEN 'excalidraw' ELSE 'binddoc' END,
                       folder_id,
                       CASE in_trash WHEN 1 THEN 'trashed' ELSE 'present' END,
                       rank, created_at, updated_at, NULL
                FROM document;

                DROP INDEX checkpoint_document;
                ALTER TABLE checkpoint RENAME COLUMN document_id TO source_id;
                CREATE INDEX checkpoint_source ON checkpoint(source_id, created_at);

                DROP TABLE document;
                """)
        }

        // The reserved Inbox: the default destination for unorganized imports. Fixed id, sorts first, never
        // deleted or renamed (guarded in `BindMetadataStore`). Created here so it always exists.
        migrator.registerMigration("v3_inbox") { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO folder (id, name, parent_folder_id, rank, is_default, created_at, updated_at)
                VALUES (?, 'Inbox', NULL, -1, 0,
                        strftime('%Y-%m-%d %H:%M:%f', 'now'), strftime('%Y-%m-%d %H:%M:%f', 'now'))
                """, arguments: [BindFolderRecord.inboxID.uuidString])
        }

        // Per-source reading position (FS-8b). Cascades with the source; position_json is a `ReadingPosition`.
        migrator.registerMigration("v4_reading_position") { db in
            try db.execute(sql: """
                CREATE TABLE reading_position (
                    source_id TEXT PRIMARY KEY NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    position_json TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                """)
        }

        // Who wrote a source and whether it can change. `origin`: user, agent, adopted (imported and web are
        // reserved). Reconcile never writes these, so a rescan can't clear a lock.
        migrator.registerMigration("v5_provenance") { db in
            try db.execute(sql: """
                ALTER TABLE source ADD COLUMN origin TEXT NOT NULL DEFAULT 'user';
                ALTER TABLE source ADD COLUMN locked INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE source ADD COLUMN generated_chat_id TEXT;
                ALTER TABLE source ADD COLUMN adopted_at TEXT;
                """)
        }

        // Links are stored by name, so a rename has to remember the old one until they are repaired. A trigger
        // writes it in the same transaction as the name, from every path that changes a name, the reconciler's
        // too. A→B→C keeps A, and going back to A clears the record.
        migrator.registerMigration("v6_rename_pending") { db in
            try db.execute(sql: """
                CREATE TABLE rename_pending (
                    source_id TEXT PRIMARY KEY NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    old_name TEXT NOT NULL,
                    old_ext TEXT,
                    new_name TEXT NOT NULL,
                    new_ext TEXT,
                    created_at TEXT NOT NULL,
                    is_deferred INTEGER NOT NULL DEFAULT 0
                );
                CREATE TRIGGER source_renamed AFTER UPDATE OF name, ext ON source
                WHEN new.is_directory = 0 AND new.storage != 'web' AND old.state != 'trashed'
                     AND (old.name IS NOT new.name OR old.ext IS NOT new.ext)
                BEGIN
                    INSERT INTO rename_pending(source_id, old_name, old_ext, new_name, new_ext, created_at)
                    VALUES (new.id, old.name, old.ext, new.name, new.ext, strftime('%Y-%m-%dT%H:%M:%f', 'now'))
                    ON CONFLICT(source_id) DO UPDATE SET new_name = excluded.new_name, new_ext = excluded.new_ext, is_deferred = 0;
                    DELETE FROM rename_pending WHERE source_id = new.id AND old_name = new_name AND old_ext IS new_ext;
                END;
                """)
        }

        // What happened, append-only. `goal_id` has no foreign key: a goal's events outlive it.
        migrator.registerMigration("v7_event_log") { db in
            try db.execute(sql: """
                CREATE TABLE event (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    time TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    source_id TEXT REFERENCES source(id) ON DELETE CASCADE,
                    goal_id TEXT,
                    ref TEXT,
                    detail TEXT
                );
                CREATE INDEX event_time ON event(time);
                CREATE INDEX event_source_time ON event(source_id, time);
                CREATE INDEX event_kind_time ON event(kind, time);
                """)
        }

        // Short things the agent keeps about you. Superseded rows are the history.
        migrator.registerMigration("v8_memory") { db in
            try db.execute(sql: """
                CREATE TABLE memory_item (
                    id TEXT PRIMARY KEY NOT NULL,
                    scope TEXT NOT NULL,
                    kind TEXT NOT NULL CHECK (kind IN ('instruction', 'fact')),
                    text TEXT NOT NULL,
                    author TEXT NOT NULL CHECK (author IN ('user', 'agent')),
                    status TEXT NOT NULL CHECK (status IN ('active', 'proposed', 'superseded')),
                    supersedes_id TEXT REFERENCES memory_item(id),
                    origin_chat_id TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX memory_item_scope_status ON memory_item(scope, status);
                """)
        }

        // What you are working toward. `chat_goal` is one row per chat that has a goal; most have none.
        migrator.registerMigration("v9_goals") { db in
            try db.execute(sql: """
                CREATE TABLE goal (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    status TEXT NOT NULL CHECK (status IN ('active', 'paused', 'done')),
                    intent TEXT NOT NULL DEFAULT '',
                    agent_notes TEXT NOT NULL DEFAULT '',
                    agent_notes_updated_at TEXT,
                    rank INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE goal_member (
                    goal_id TEXT NOT NULL REFERENCES goal(id) ON DELETE CASCADE,
                    member_kind TEXT NOT NULL CHECK (member_kind IN ('source', 'folder', 'linked_folder')),
                    member_id TEXT NOT NULL,
                    added_at TEXT NOT NULL,
                    PRIMARY KEY (goal_id, member_kind, member_id)
                ) WITHOUT ROWID;
                CREATE TABLE chat_goal (
                    chat_id TEXT PRIMARY KEY NOT NULL,
                    goal_id TEXT NOT NULL REFERENCES goal(id) ON DELETE CASCADE,
                    set_at TEXT NOT NULL
                );
                """)
        }

        // Places you flagged. `page_index` and `pos_start` are copied out of the anchor for ordering.
        migrator.registerMigration("v10_marks") { db in
            try db.execute(sql: """
                CREATE TABLE mark (
                    id TEXT PRIMARY KEY NOT NULL,
                    source_id TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    anchor_json TEXT NOT NULL,
                    quote TEXT NOT NULL,
                    intent TEXT NOT NULL CHECK (intent IN ('revisit', 'explain', 'note')),
                    author TEXT NOT NULL CHECK (author IN ('user', 'agent')),
                    note_text TEXT,
                    status TEXT NOT NULL CHECK (status IN ('active', 'archived', 'orphaned')),
                    page_index INTEGER,
                    pos_start INTEGER,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX mark_reading_order ON mark(source_id, page_index, pos_start);
                CREATE INDEX mark_created ON mark(created_at);
                """)
        }

        // What you answered and how it went. State is a view over evidence, so no level is ever stored.
        migrator.registerMigration("v11_understanding") { db in
            try db.execute(sql: """
                CREATE TABLE topic (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    match_key TEXT NOT NULL UNIQUE,
                    aliases TEXT NOT NULL DEFAULT '[]',
                    created_at TEXT NOT NULL
                );
                CREATE TABLE evidence (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    time TEXT NOT NULL,
                    topic_id TEXT NOT NULL REFERENCES topic(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('practice', 'probe', 'explain', 'self')),
                    outcome REAL CHECK (outcome IS NULL OR outcome BETWEEN 0 AND 1),
                    grader TEXT CHECK (grader IS NULL OR grader IN ('rule', 'model', 'self')),
                    confidence REAL CHECK (confidence IS NULL OR confidence BETWEEN 0 AND 1),
                    hints INTEGER,
                    latency_ms INTEGER,
                    source_id TEXT REFERENCES source(id) ON DELETE SET NULL,
                    anchor_json TEXT,
                    chat_id TEXT,
                    detail TEXT
                );
                CREATE INDEX evidence_topic_time ON evidence(topic_id, time);
                CREATE INDEX evidence_source ON evidence(source_id) WHERE source_id IS NOT NULL;
                CREATE TABLE observation (
                    id TEXT PRIMARY KEY NOT NULL,
                    topic_id TEXT NOT NULL REFERENCES topic(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('misconception', 'strength', 'note')),
                    text TEXT NOT NULL,
                    evidence_ids TEXT NOT NULL,
                    status TEXT NOT NULL CHECK (status IN ('active', 'superseded')),
                    supersedes_id TEXT REFERENCES observation(id),
                    created_at TEXT NOT NULL
                );
                CREATE INDEX observation_topic ON observation(topic_id, status);
                CREATE VIEW v_topic_state AS
                SELECT topic.id AS topic_id, topic.name AS name,
                    (SELECT COUNT(*) FROM evidence WHERE topic_id = topic.id) AS attempts,
                    (SELECT AVG(outcome) FROM (
                        SELECT outcome FROM evidence
                        WHERE topic_id = topic.id AND outcome IS NOT NULL
                        ORDER BY time DESC, id DESC LIMIT 10
                    )) AS accuracy,
                    (SELECT AVG(confidence - outcome) FROM evidence
                     WHERE topic_id = topic.id AND confidence IS NOT NULL AND outcome IS NOT NULL) AS calibration_gap,
                    (SELECT MAX(time) FROM evidence WHERE topic_id = topic.id) AS last_evidence_at
                FROM topic;
                """)
        }

        // Derived, but in `Bind.sqlite` because it costs money to rebuild.
        migrator.registerMigration("v12_source_digest") { db in
            try db.execute(sql: """
                CREATE TABLE source_digest (
                    source_id TEXT PRIMARY KEY NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    fingerprint TEXT NOT NULL,
                    summary TEXT NOT NULL,
                    topic_ids TEXT NOT NULL,
                    model TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                """)
        }

        // Marks, complete: the `proposed` status, `resolved_at` and `section` need a table rebuild (a CHECK can't be
        // altered), which also gives `mark` a stable integer key for its search row. Then replies, paragraph
        // attachments and contextual full-text search.
        migrator.registerMigration("v13_marks_full") { db in
            try db.execute(sql: """
                CREATE TABLE mark_new (
                    seq INTEGER PRIMARY KEY,
                    id TEXT NOT NULL UNIQUE,
                    source_id TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    anchor_json TEXT NOT NULL,
                    quote TEXT NOT NULL,
                    intent TEXT NOT NULL CHECK (intent IN ('revisit', 'explain', 'note')),
                    author TEXT NOT NULL CHECK (author IN ('user', 'agent')),
                    note_text TEXT,
                    status TEXT NOT NULL CHECK (status IN ('active', 'proposed', 'archived', 'orphaned')),
                    section TEXT,
                    page_index INTEGER,
                    pos_start INTEGER,
                    resolved_at TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                INSERT INTO mark_new(id, source_id, anchor_json, quote, intent, author, note_text, status, page_index, pos_start, created_at, updated_at)
                    SELECT id, source_id, anchor_json, quote, intent, author, note_text, status, page_index, pos_start, created_at, updated_at
                    FROM mark ORDER BY created_at;
                DROP TABLE mark;
                ALTER TABLE mark_new RENAME TO mark;
                CREATE INDEX mark_reading_order ON mark(source_id, page_index, pos_start);
                CREATE INDEX mark_created ON mark(created_at);

                CREATE TABLE mark_reply (
                    id TEXT PRIMARY KEY NOT NULL,
                    mark_id TEXT NOT NULL REFERENCES mark(id) ON DELETE CASCADE,
                    author TEXT NOT NULL CHECK (author IN ('user', 'agent')),
                    body TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX mark_reply_mark ON mark_reply(mark_id, created_at);

                CREATE TABLE mark_attachment (
                    id TEXT PRIMARY KEY NOT NULL,
                    mark_id TEXT NOT NULL REFERENCES mark(id) ON DELETE CASCADE,
                    note_source_id TEXT NOT NULL REFERENCES source(id) ON DELETE CASCADE,
                    anchor_json TEXT NOT NULL,
                    pos_start INTEGER,
                    author TEXT NOT NULL CHECK (author IN ('user', 'agent')),
                    status TEXT NOT NULL CHECK (status IN ('active', 'orphaned')),
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX mark_attachment_mark ON mark_attachment(mark_id);
                CREATE INDEX mark_attachment_note ON mark_attachment(note_source_id, pos_start);

                CREATE VIRTUAL TABLE mark_fts USING fts5(
                    quote, note, replies, context, source,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                """)
            try db.execute(sql: MarkSearchSQL.triggers)
            try db.execute(sql: "INSERT INTO mark_fts(rowid, quote, note, replies, context, source) SELECT \(MarkSearchSQL.columns(of: "mark")) FROM mark")
        }

        return migrator
    }
}

/// The search row of a mark: rowid `mark.seq`; `context` is the section, the heading path and the quote's
/// prefix and suffix, read from the anchor JSON, so a query naming a chapter or a nearby word finds the mark.
nonisolated enum MarkSearchSQL {
    /// The FTS columns (rowid first) for the mark row named `m`, as a select list.
    static func columns(of m: String) -> String {
        """
        \(m).seq, \(m).quote, coalesce(\(m).note_text, ''),
        coalesce((SELECT group_concat(body, char(10)) FROM mark_reply WHERE mark_id = \(m).id), ''),
        trim(coalesce(\(m).section, '') || ' ' ||
             coalesce((SELECT group_concat(h.value, ' ') FROM json_each(\(m).anchor_json, '$.selectors') s, json_each(s.value, '$.path') h
                       WHERE json_extract(s.value, '$.type') = 'headingPath'), '') || ' ' ||
             coalesce((SELECT group_concat(json_extract(s.value, '$.prefix') || ' ' || json_extract(s.value, '$.suffix'), ' ')
                       FROM json_each(\(m).anchor_json, '$.selectors') s WHERE json_extract(s.value, '$.type') = 'textQuote'), '')),
        coalesce((SELECT name FROM source WHERE id = \(m).source_id), '')
        """
    }

    static let triggers = """
        CREATE TRIGGER mark_fts_insert AFTER INSERT ON mark BEGIN
            INSERT INTO mark_fts(rowid, quote, note, replies, context, source) SELECT \(columns(of: "new"));
        END;
        CREATE TRIGGER mark_fts_update AFTER UPDATE OF quote, note_text, anchor_json, section ON mark BEGIN
            DELETE FROM mark_fts WHERE rowid = old.seq;
            INSERT INTO mark_fts(rowid, quote, note, replies, context, source) SELECT \(columns(of: "new"));
        END;
        CREATE TRIGGER mark_fts_delete AFTER DELETE ON mark BEGIN
            DELETE FROM mark_fts WHERE rowid = old.seq;
        END;
        CREATE TRIGGER mark_reply_fts_insert AFTER INSERT ON mark_reply BEGIN
            UPDATE mark_fts SET replies = (SELECT group_concat(body, char(10)) FROM mark_reply WHERE mark_id = new.mark_id)
            WHERE rowid = (SELECT seq FROM mark WHERE id = new.mark_id);
        END;
        CREATE TRIGGER mark_reply_fts_delete AFTER DELETE ON mark_reply BEGIN
            UPDATE mark_fts SET replies = coalesce((SELECT group_concat(body, char(10)) FROM mark_reply WHERE mark_id = old.mark_id), '')
            WHERE rowid = (SELECT seq FROM mark WHERE id = old.mark_id);
        END;
        CREATE TRIGGER mark_fts_source_name AFTER UPDATE OF name ON source BEGIN
            UPDATE mark_fts SET source = new.name WHERE rowid IN (SELECT seq FROM mark WHERE source_id = new.id);
        END;
        """
}
