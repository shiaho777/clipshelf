extension SQLiteHistoryStore {
    static let migrations: [(version: Int, sql: String)] = [
        (1, """
        CREATE TABLE IF NOT EXISTS clipboard_items (
            id TEXT PRIMARY KEY,
            content TEXT NOT NULL DEFAULT '',
            rtf_data BLOB,
            type TEXT NOT NULL,
            timestamp REAL NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            use_count INTEGER NOT NULL DEFAULT 0,
            image_hash TEXT,
            image_file_name TEXT,
            ocr_text TEXT,
            source_bundle_id TEXT,
            source_app_name TEXT,
            is_sensitive INTEGER NOT NULL DEFAULT 0,
            expires_at REAL
        )
        """),
        (2, """
        CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_fts
        USING fts5(
            content, ocr_text, source_app_name,
            content='clipboard_items',
            content_rowid='rowid'
        );
        CREATE TRIGGER IF NOT EXISTS clipboard_items_ai
        AFTER INSERT ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            VALUES (
                new.rowid,
                new.content,
                coalesce(new.ocr_text, ''),
                coalesce(new.source_app_name, '')
            );
        END;
        CREATE TRIGGER IF NOT EXISTS clipboard_items_ad
        AFTER DELETE ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(clipboard_fts, rowid, content, ocr_text, source_app_name)
            VALUES (
                'delete',
                old.rowid,
                old.content,
                coalesce(old.ocr_text, ''),
                coalesce(old.source_app_name, '')
            );
        END;
        CREATE TRIGGER IF NOT EXISTS clipboard_items_au
        AFTER UPDATE ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(clipboard_fts, rowid, content, ocr_text, source_app_name)
            VALUES (
                'delete',
                old.rowid,
                old.content,
                coalesce(old.ocr_text, ''),
                coalesce(old.source_app_name, '')
            );
            INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            VALUES (
                new.rowid,
                new.content,
                coalesce(new.ocr_text, ''),
                coalesce(new.source_app_name, '')
            );
        END;
        INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            SELECT rowid, content, coalesce(ocr_text, ''), coalesce(source_app_name, '')
            FROM clipboard_items;
        """),
        (3, """
        ALTER TABLE clipboard_items ADD COLUMN content_enc BLOB;
        ALTER TABLE clipboard_items ADD COLUMN rtf_enc BLOB;
        ALTER TABLE clipboard_items ADD COLUMN is_enc INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE clipboard_items ADD COLUMN embedding BLOB;
        """),
        (4, """
        DROP TABLE IF EXISTS clipboard_fts;
        DROP TRIGGER IF EXISTS clipboard_items_ai;
        DROP TRIGGER IF EXISTS clipboard_items_ad;
        DROP TRIGGER IF EXISTS clipboard_items_au;
        CREATE VIRTUAL TABLE clipboard_fts
        USING fts5(
            content, ocr_text, source_app_name,
            content='clipboard_items',
            content_rowid='rowid',
            tokenize='trigram'
        );
        CREATE TRIGGER clipboard_items_ai
        AFTER INSERT ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            VALUES (new.rowid, new.content, coalesce(new.ocr_text,''), coalesce(new.source_app_name,''));
        END;
        CREATE TRIGGER clipboard_items_ad
        AFTER DELETE ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(clipboard_fts, rowid, content, ocr_text, source_app_name)
            VALUES ('delete', old.rowid, old.content, coalesce(old.ocr_text,''), coalesce(old.source_app_name,''));
        END;
        CREATE TRIGGER clipboard_items_au
        AFTER UPDATE ON clipboard_items BEGIN
            INSERT INTO clipboard_fts(clipboard_fts, rowid, content, ocr_text, source_app_name)
            VALUES ('delete', old.rowid, old.content, coalesce(old.ocr_text,''), coalesce(old.source_app_name,''));
            INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            VALUES (new.rowid, new.content, coalesce(new.ocr_text,''), coalesce(new.source_app_name,''));
        END;
        INSERT INTO clipboard_fts(clipboard_fts) VALUES('rebuild');
        """),
        (5, """
        CREATE INDEX IF NOT EXISTS idx_clipboard_items_order
        ON clipboard_items(is_pinned DESC, timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_clipboard_items_embedding_order
        ON clipboard_items(is_pinned DESC, timestamp DESC)
        WHERE embedding IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_clipboard_items_expires
        ON clipboard_items(expires_at)
        WHERE expires_at IS NOT NULL;
        """),
        (6, """
        ALTER TABLE clipboard_items ADD COLUMN is_screenshot INTEGER NOT NULL DEFAULT 0;
        """),
        (7, """
        ALTER TABLE clipboard_items ADD COLUMN fp INTEGER;
        DROP TRIGGER IF EXISTS clipboard_items_au;
        CREATE TRIGGER clipboard_items_au
        AFTER UPDATE ON clipboard_items
        WHEN old.content IS NOT new.content
          OR old.ocr_text IS NOT new.ocr_text
          OR old.source_app_name IS NOT new.source_app_name
        BEGIN
            INSERT INTO clipboard_fts(clipboard_fts, rowid, content, ocr_text, source_app_name)
            VALUES ('delete', old.rowid, old.content, coalesce(old.ocr_text,''), coalesce(old.source_app_name,''));
            INSERT INTO clipboard_fts(rowid, content, ocr_text, source_app_name)
            VALUES (new.rowid, new.content, coalesce(new.ocr_text,''), coalesce(new.source_app_name,''));
        END;
        """)
    ]

    static var currentSchemaVersion: Int {
        migrations.last?.version ?? 0
    }
}
