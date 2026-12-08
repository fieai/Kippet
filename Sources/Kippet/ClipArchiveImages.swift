import Foundation
import SQLite3

extension ClipArchive {
    func externalizingImages(_ original: Clip) -> Clip {
        var clip = original
        var pending: [ClipBlobKind: Data] = [:]
        if clip.imageBlob == nil, case let .image(data, format) = clip.storedPayload, !data.isEmpty {
            clip.imageBlob = ClipImageReference(ClipImage(data: data, format: format))
            clip.storedPayload = .image(Data(), format: format)
            pending[.image] = data
        }
        if let snapshot = clip.imageSnapshot {
            clip.snapshotBlob = ClipImageReference(snapshot)
            clip.imageSnapshot = nil
            pending[.snapshot] = snapshot.data
        }
        if !pending.isEmpty {
            for kind in ClipBlobKind.allCases where pending[kind] == nil {
                pending[kind] = clip.blobSource?.staged(kind)
            }
            clip.blobSource = ClipBlobSource(archive: self, pending: pending)
        }
        return clip
    }

    func readBlob(id: Clip.ID, kind: ClipBlobKind, reference: ClipImageReference) throws -> Data {
        try withDatabase(readOnly: true) { db in try readBlob(id: id, kind: kind, reference: reference, in: db) }
    }

    func readBlob(id: Clip.ID, kind: ClipBlobKind, reference: ClipImageReference, in db: Database) throws -> Data {
        try db.withStatement("SELECT data FROM clip_blobs WHERE id = ? AND kind = ? AND digest = ?") { statement in
            try db.bind(id.uuidString, to: statement, at: 1)
            try db.bind(kind.rawValue, to: statement, at: 2)
            try db.bind(reference.digest.hash, to: statement, at: 3)
            guard try db.nextRow(statement), Int(sqlite3_column_bytes(statement, 0)) == reference.byteCount else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return try db.data(in: statement)
        }
    }

    struct StoredBlob: Sendable {
        let id: Clip.ID
        let kind: ClipBlobKind
        let reference: ClipImageReference
    }

    /// Whether the archive holds every referenced image, checked by length without reading the bytes.
    /// One connection serves the whole batch: opening one per image costs more than the lookups.
    func hasBlobs(_ blobs: [StoredBlob]) throws -> Bool {
        guard !blobs.isEmpty else { return true }
        return try withDatabase(readOnly: true) { db in
            try db.withStatement("SELECT length(data) FROM clip_blobs WHERE id = ? AND kind = ? AND digest = ?") {
                statement in
                for blob in blobs {
                    try db.bind(blob.id.uuidString, to: statement, at: 1)
                    try db.bind(blob.kind.rawValue, to: statement, at: 2)
                    try db.bind(blob.reference.digest.hash, to: statement, at: 3)
                    guard try db.nextRow(statement),
                          sqlite3_column_int64(statement, 0) == Int64(blob.reference.byteCount) else { return false }
                    try db.check(sqlite3_reset(statement))
                }
                return true
            }
        }
    }

    func migrateInlineImages(_ db: Database) throws {
        guard try !db.imageMigrationIsFinished() else { return }
        try db.ensureBlobTable()
        try db.transaction {
            guard try !db.imageMigrationIsFinished() else { return }
            let decoder = PropertyListDecoder()
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            // Keep positions stable while walking the old rows and replacing their contents.
            var position = Int64.min
            try db.withStatement("SELECT content, position FROM clips WHERE position > ? ORDER BY position LIMIT 1") {
                statement in
                while try autoreleasepool(invoking: {
                    try db.check(sqlite3_bind_int64(statement, 1, position))
                    guard try db.nextRow(statement) else { return false }
                    let inline = try decoder.decode(Clip.self, from: db.data(in: statement))
                    position = sqlite3_column_int64(statement, 1)
                    try db.check(sqlite3_reset(statement))
                    let clip = externalizingImages(inline)
                    if clip.blobSource != nil {
                        try db.writeBlobs(for: clip)
                        try db.withStatement("UPDATE clips SET content = ? WHERE position = ?") { update in
                            try db.bind(encoder.encode(clip), to: update, at: 1)
                            try db.check(sqlite3_bind_int64(update, 2, position))
                            try db.finishWrite(update)
                        }
                    }
                    return true
                }) {}
            }
            try db.finishImageMigration()
        }
    }
}

extension Database {
    // A rowid table keeps (id, kind) in a small index. The first version declared the table WITHOUT ROWID,
    // where SQLite loads each compared row whole, image bytes included, so every lookup read nearby images.
    private static func blobTableSchema(_ name: String) -> String {
        """
        CREATE TABLE \(name) (
            id TEXT NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
            kind TEXT NOT NULL,
            digest TEXT NOT NULL,
            data BLOB NOT NULL,
            PRIMARY KEY (id, kind)
        )
        """
    }

    func ensureBlobTable() throws {
        guard try !hasTable("clip_blobs") else { return }
        try execute(Self.blobTableSchema("clip_blobs"))
    }

    /// Rewrites a WITHOUT ROWID image table as a rowid table with the same name, columns and constraints,
    /// so older builds keep reading and writing it. Returns whether it rewrote the table.
    func upgradeBlobTable() throws -> Bool {
        guard try blobTableIsWithoutRowID() else { return false }
        return try transaction {
            guard try blobTableIsWithoutRowID() else { return false }
            try execute("""
                DROP TABLE IF EXISTS clip_blobs_upgrade;
                \(Self.blobTableSchema("clip_blobs_upgrade"));
                INSERT INTO clip_blobs_upgrade (id, kind, digest, data) SELECT id, kind, digest, data FROM clip_blobs;
                DROP TABLE clip_blobs;
                ALTER TABLE clip_blobs_upgrade RENAME TO clip_blobs;
                """)
            return true
        }
    }

    private func blobTableIsWithoutRowID() throws -> Bool {
        try withStatement("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'clip_blobs'") { statement in
            guard try nextRow(statement), let sql = sqlite3_column_text(statement, 0) else { return false }
            return String(cString: sql).uppercased().contains("WITHOUT ROWID")
        }
    }

    func imageMigrationIsFinished() throws -> Bool {
        try withStatement("SELECT 1 FROM metadata WHERE key = 'inlineImagesV1'") { try nextRow($0) }
    }

    func finishImageMigration() throws {
        try execute("""
            INSERT INTO metadata (key, content) VALUES ('inlineImagesV1', X'01');
            PRAGMA user_version = 2;
            """)
    }

    /// Clips whose referenced images are neither staged nor stored, so `writeBlobs` would fail for them.
    func clipsMissingBlobs(_ clips: [Clip]) throws -> [Clip] {
        var missing: [Clip] = []
        let unstaged = clips.filter { clip in
            ClipBlobKind.allCases.contains { kind in
                (kind == .image ? clip.imageBlob : clip.snapshotBlob) != nil && clip.blobSource?.staged(kind) == nil
            }
        }
        guard !unstaged.isEmpty else { return [] }
        guard try hasTable("clip_blobs") else { return unstaged }
        try withStatement("SELECT 1 FROM clip_blobs WHERE id = ? AND kind = ? AND digest = ?") { statement in
            for clip in unstaged {
                for kind in ClipBlobKind.allCases {
                    guard let reference = kind == .image ? clip.imageBlob : clip.snapshotBlob,
                          clip.blobSource?.staged(kind) == nil else { continue }
                    try bind(clip.id.uuidString, to: statement, at: 1)
                    try bind(kind.rawValue, to: statement, at: 2)
                    try bind(reference.digest.hash, to: statement, at: 3)
                    let stored = try nextRow(statement)
                    try check(sqlite3_reset(statement))
                    guard stored else {
                        missing.append(clip)
                        break
                    }
                }
            }
        }
        return missing
    }

    func writeBlobs(for clip: Clip) throws {
        try withStatement("DELETE FROM clip_blobs WHERE id = ? AND kind = ? AND digest <> ?") { deletion in
            for kind in ClipBlobKind.allCases {
                let reference = kind == .image ? clip.imageBlob : clip.snapshotBlob
                try bind(clip.id.uuidString, to: deletion, at: 1)
                try bind(kind.rawValue, to: deletion, at: 2)
                try bind(reference?.digest.hash ?? "", to: deletion, at: 3)
                try finishWrite(deletion)
                guard let reference else { continue }

                if let data = clip.blobSource?.staged(kind) {
                    try withStatement("""
                        INSERT INTO clip_blobs (id, kind, digest, data) VALUES (?, ?, ?, ?)
                        ON CONFLICT(id, kind) DO NOTHING
                        """) { statement in
                        try bind(clip.id.uuidString, to: statement, at: 1)
                        try bind(kind.rawValue, to: statement, at: 2)
                        try bind(reference.digest.hash, to: statement, at: 3)
                        try bind(data, to: statement, at: 4)
                        try finishWrite(statement)
                    }
                } else {
                    try withStatement("SELECT 1 FROM clip_blobs WHERE id = ? AND kind = ? AND digest = ?") { statement in
                        try bind(clip.id.uuidString, to: statement, at: 1)
                        try bind(kind.rawValue, to: statement, at: 2)
                        try bind(reference.digest.hash, to: statement, at: 3)
                        guard try nextRow(statement) else { throw CocoaError(.fileReadNoSuchFile) }
                    }
                }
            }
        }
    }
}
