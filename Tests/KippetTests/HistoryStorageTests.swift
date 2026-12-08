import AppKit
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import Kippet

@MainActor
struct HistoryStorageTests {
    @Test func oldSQLiteImagePastesWithOriginalBytes() async throws {
        let png = try imageBytes()
        let image = ClipImage(data: png, format: UTType.png.identifier)
        let original = Clip(id: UUID(), payload: image.payload, date: .now)
        let file = Clip(
            id: UUID(), payload: .files([URL(fileURLWithPath: "/missing.png")]),
            date: .now, imageSnapshot: image
        )
        try await withArchive { archive, databaseURL in
            try createOldLibrary([original, file], at: databaseURL)
            // Read-only consumers can open v1 rows before the app upgrades them.
            let old = try archive.load(readOnly: true, materializingImages: false).clips
            #expect(old.first?.storedPayload == image.payload)
            #expect(old.last?.imageSnapshot == image)

            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let store = ClipboardStore(board: board, archive: archive)
            let loaded = try #require(store.clips.first)
            let loadedFile = try #require(store.clips.last)
            #expect(loaded.id == original.id)
            #expect(await store.pastePayload(for: loaded) == image.payload)
            #expect(await store.pastePayload(for: loadedFile) == image.payload)
            #expect(await store.pastePayload(for: loadedFile, asFile: true) == file.storedPayload)
            if board.setString("可写", forType: .string) {
                let result = await store.copy(loaded)
                #expect(result == .written(board.changeCount))
                #expect(board.data(forType: .png) == png)
            }
        }
    }

    @Test func originalsAreReleasedAfterCommitAndLazyAfterReload() async throws {
        let png = try imageBytes()
        let image = ClipImage(data: png, format: UTType.png.identifier)
        try await withArchive { archive, _ in
            let store = ClipboardStore(board: nil, archive: archive)
            let original = Clip(id: UUID(), payload: image.payload, date: .now)
            let urls = [URL(fileURLWithPath: "/missing.png")]
            let file = Clip(id: UUID(), payload: .files(urls), date: .now, imageSnapshot: image)
            #expect(store.recordCapture(original))
            #expect(store.recordCapture(file))
            store.flush()
            let current = try #require(store.clips.first { $0.id == original.id })
            #expect(current.storedPayload.size == 0)
            #expect(current.blobSource?.staged(.image) == nil)

            let reloaded = ClipboardStore(board: nil, archive: archive)
            let loaded = try #require(reloaded.clips.first { $0.id == original.id })
            let loadedFile = try #require(reloaded.clips.first { $0.id == file.id })
            #expect(loaded.storedPayload == .image(Data(), format: image.format))
            #expect(loaded.imageBlob?.byteCount == png.count)
            #expect(loaded.imageBlob?.width == 1)
            #expect(loaded.imageBlob?.height == 1)
            #expect(loaded.size == original.size)
            #expect(loadedFile.imageSnapshot == nil)
            #expect(loadedFile.snapshotBlob?.byteCount == png.count)
            #expect(loadedFile.size == file.size)
            #expect(try loaded.readPreviewImage()?.data == png)
            #expect(try loadedFile.readImageSnapshot()?.data == png)

            if let type = UTType(image.format), type.conforms(to: .image) {
                let drag = try #require(ShelfDrag.writers(for: loaded).first as? NSFilePromiseProvider)
                #expect(drag.pasteboardPropertyList(forType: .png) as? Data == png)
            }
            let stack = PasteStack()
            #expect(stack.append([loaded, loadedFile]))
            reloaded.clearHistory()
            reloaded.flush()
            #expect((try? loaded.readPreviewImage()) == nil)
            #expect(try stack.next?.clip.readPreviewImage()?.data == png)
        }
    }

    @Test func syncAndMCPReadPersistedImageContent() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, _ in
            let clip = Clip(id: UUID(), payload: image.payload, date: .now, isFavorite: true)
            try archive.write(upserting: [clip], removing: [])
            let store = ClipboardStore(board: nil, archive: archive)
            let saved = try #require(store.clips.first)
            #expect(saved.storedPayload.size == 0)
            #expect(saved == clip)
            var blobs = SyncBlobs()
            let records = try store.syncLibrary().records(blobs: &blobs)
            #expect(records.clips.first?.payload == .image(.init(blob: SyncBlob(image.data), format: image.format)))
            #expect(try blobs.load(SyncBlob(image.data)) == image.data)

            let server = MCPServer(
                version: "test", access: { .init(enabled: true) },
                loadHistory: { try archive.load(readOnly: true, materializingImages: false) },
                sendSnippet: { _ in false }
            )
            let request = """
                {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_clip","arguments":{"id":"\(clip.id)"}}}
                """
            let reply = try #require(server.handle(request).first)
            let envelope = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
            let result = try #require(envelope["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let text = try #require(content.first?["text"] as? String)
            let detail = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(detail["image_size"] as? [String: Int] == ["width": 1, "height": 1, "bytes": image.data.count])
        }
    }

    @Test func deletingImageRemovesBlobAndUndoRestoresIt() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let original = Clip(id: UUID(), payload: image.payload, date: .now)
            try archive.write(upserting: [original], removing: [])
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(try blobCount(at: databaseURL) == 1)
            let deleted = try #require(store.remove(original.id))
            store.flush()
            #expect(try blobCount(at: databaseURL) == 0)
            #expect(store.restore(deleted))
            store.flush()
            #expect(try blobCount(at: databaseURL) == 1)
            let reloaded = try #require(try archive.loadLibrary().clips.first)
            #expect(try reloaded.readPreviewImage() == image)
        }
    }

    @Test func failedImageMigrationLeavesLegacyBytesReadable() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        let original = Clip(id: UUID(), payload: image.payload, date: .now)
        try await withArchive { archive, databaseURL in
            try createOldLibrary([original], at: databaseURL)
            let trigger = """
                CREATE TRIGGER deny_migration BEFORE UPDATE ON clips
                BEGIN SELECT RAISE(ABORT, 'fixture'); END
                """
            try withDatabase(databaseURL) { db in
                try #require(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
            }
            let inline = try #require(try archive.loadLibrary().clips.first)
            #expect(inline.storedPayload == image.payload)
            #expect(inline.imageBlob == nil)
            let new = Clip(id: UUID(), payload: .link("https://example.com"), date: .now)
            try archive.write(upserting: [new], removing: [])
            #expect(try archive.loadLibrary().clips.map(\.id) == [new.id, original.id])
            try withDatabase(databaseURL) { db in
                try #require(sqlite3_exec(db, "DROP TRIGGER deny_migration", nil, nil, nil) == SQLITE_OK)
            }
            let migrated = try #require(try archive.loadLibrary().clips.last)
            #expect(migrated.imageBlob != nil)
            #expect(try migrated.readPreviewImage() == image)
        }
    }

    @Test func repeatedCaptureReusesCardAndBackfillsLegacyHash() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let original = Clip(id: UUID(), payload: image.payload, date: .distantPast)
            try createOldLibrary([original], at: databaseURL)
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.clips.first?.contentHash == nil)

            let duplicate = Clip(id: UUID(), payload: image.payload, date: .now, sourceName: "测试")
            #expect(store.recordCapture(duplicate))
            #expect(store.recordCapture(duplicate))
            #expect(store.clips.map(\.id) == [original.id])
            #expect(store.clips.first?.contentHash?.count == 64)
            store.flush()
            let loaded = try #require(try archive.loadLibrary().clips.first)
            #expect(loaded.contentHash == store.clips.first?.contentHash)
            #expect(try loaded.readPayload() == image.payload)

            let new = Clip(id: UUID(), payload: .text("新卡片", rtf: nil, html: nil), date: .now)
            #expect(store.recordCapture(new))
            #expect(store.recordCapture(Clip(id: UUID(), payload: new.payload, date: .now)))
            #expect(store.clips.map(\.id) == [new.id, original.id])
            store.flush()
        }
    }

    @Test func hashRespectsCanonicalTextEqualityAndChecksEqualDigest() {
        func clip(_ text: String, rtf: Data? = nil) -> Clip {
            var result = Clip(id: UUID(), payload: .text(text, rtf: rtf, html: nil), date: .now)
            result.contentHash = result.computeContentHash()
            return result
        }
        let canonical = clip("caf\u{e9}")
        let decomposed = clip("cafe\u{301}")
        #expect(canonical.contentHash == decomposed.contentHash)
        #expect(canonical.matchesCapture(decomposed))
        #expect(canonical.contentHash != clip("caf\u{e9}", rtf: Data()).contentHash)
        var collision = clip("other")
        collision.contentHash = canonical.contentHash
        #expect(!canonical.matchesCapture(collision))
    }

    @Test func ftsBackfillAndUpdatesMatchMemoryScanInHistoryOrder() async throws {
        try await withArchive { archive, databaseURL in
            let groupID = UUID()
            let title = Clip(id: UUID(), payload: .link("placeholder"), date: .now, groupIDs: [groupID],
                             title: "Search Needle")
            let plain = Clip(id: UUID(), payload: .text("Search Needle 搜索片段", rtf: nil, html: nil), date: .now,
                             groupIDs: [groupID])
            let ocr = Clip(id: UUID(), payload: .image(Data([42]), format: "public.png"), date: .now,
                           recognizedText: "OCR文本命中")
            let barcode = Clip(id: UUID(), payload: .image(Data([7]), format: "public.png"), date: .now,
                               barcodePayloads: ["scan barcode", "条码文本"])
            let source = Clip(id: UUID(), payload: .link("placeholder"), date: .now,
                              sourceBundleIdentifier: "Source Match")
            let unicode = Clip(id: UUID(), payload: .text("Cafe\u{301} ＡＢＣ Straße", rtf: nil, html: nil), date: .now)
            let quoted = Clip(id: UUID(), payload: .text("an \"AND\"", rtf: nil, html: nil), date: .now)
            let fillers = (0..<2_001).map { number in
                Clip(id: UUID(), payload: .text("记录 filler \(number)", rtf: nil, html: nil), date: .distantPast)
            }
            try createOldLibrary([title, plain, ocr, barcode, source, unicode, quoted] + fillers, at: databaseURL)
            let store = ClipboardStore(board: nil, archive: archive)
            let group = ClipGroup(id: groupID, name: "收藏", cardOrder: [plain.id, title.id])
            store.groups = [group]

            @MainActor func check(_ query: String, group: ClipGroup? = nil, kind: ClipKind? = nil) {
                let filter = HistoryFilter(
                    search: query, contentType: kind.map(HistoryContentType.kind), favoritesOnly: false,
                    sourceName: nil, groupID: group?.id, sourceBundleIdentifier: nil, locale: .current
                )
                let expected = store.clips.filter(filter.includes)
                let actual = store.filtered(query: query, kind: kind, favoritesOnly: false, groupID: group?.id)
                #expect(actual.map(\.id) == (group?.ordered(expected) ?? expected).map(\.id))
            }

            @MainActor func candidates(_ query: String) -> Set<UUID>? {
                store.searchToken.flatMap { archive.searchCandidates(for: query, token: $0) }
            }

            if HistorySearchIndex.isAvailable {
                let english = try #require(candidates("search needle"))
                #expect(english.isSuperset(of: [title.id, plain.id]))
                #expect(english.count < 10)
                let chinese = try #require(candidates("搜索片段"))
                #expect(chinese.contains(plain.id))
                #expect(chinese.count < 10)
                #expect(candidates("文本命")?.contains(ocr.id) == true)
                #expect(candidates("scan barcode")?.contains(barcode.id) == true)
                #expect(candidates("source match")?.contains(source.id) == true)
                #expect(candidates("cafe")?.contains(unicode.id) == true)
            }
            #expect(candidates("搜") == nil)
            #expect(candidates("搜索") == nil)
            for query in [
                "search needle", "SEARCH", "搜索片段", "文本命", "scan barcode", "条码文本", "source match",
                "cafe", "abc", "strasse", "\"AND\"", "未命中", "搜", "搜索",
            ] {
                check(query)
            }
            check("search needle", group: group)
            check("文本命", kind: .image)
            check("文本命", kind: .text)

            #expect(store.rename(title.id, title: "updated title"))
            _ = store.remove(plain.id)
            // The live snapshot already includes changes still on the writer queue.
            check("updated title")
            check("search needle")
            store.flush()
            if HistorySearchIndex.isAvailable {
                #expect(candidates("search needle")?.contains(title.id) == false)
                #expect(candidates("search needle")?.contains(plain.id) == false)
                #expect(candidates("updated title")?.contains(title.id) == true)
            }
            check("updated Title")
            check("SEARCH NEEDLE")
        }
    }

    @Test func searchNormalizationDropsPunctuationAndSeparators() {
        #expect(HistorySearchIndex.normalized(" A,b_2！甲，乙。、“丙”—‘丁’…（戊）＿\t\u{00A0}\u{2028}\u{2029}")
                == "Ab2甲乙丙丁戊")
        for scalar in ["１", "Ａ", "ａ", "〇", "々", "\u{0301}", "é", "😀", "＋"] {
            #expect(HistorySearchIndex.normalized("abc\(scalar)") == nil, "\(scalar)")
        }
    }

    @Test func smallHistorySearchUsesIndexAndMatchesMemoryScanInOrder() async throws {
        try await withArchive { archive, _ in
            let store = ClipboardStore(board: nil, archive: archive)
            let texts = [
                "alpha，Beta。中文、标点", "ALPHA,BETA 中文标点", "alpha beta ＡＢＣ", "Café noir",
                "Cafe\u{301} latte", "😀 ALPHA,BETA", "ａｂｃ１２３", "「中文」——“标点”…", "普通文字 unrelated.",
            ]
            let clips = texts.map { Clip(id: UUID(), payload: .text($0, rtf: nil, html: nil), date: .now) }
            for clip in clips {
                #expect(store.recordCapture(clip))
            }
            store.flush()
            let token = try #require(store.searchToken)
            let candidates = try #require(archive.searchCandidates(for: "alpha，beta", token: token))
            #expect(candidates.contains(clips[0].id))
            #expect(candidates.contains(clips[1].id))
            #expect(candidates.contains(clips[5].id))
            #expect(!candidates.contains(clips[7].id))
            #expect(!candidates.contains(clips[8].id))
            #expect(archive.searchCandidates(for: "中文标点", token: token)?.contains(clips[0].id) == true)
            #expect(archive.searchCandidates(for: "中", token: token) == nil)
            #expect(archive.searchCandidates(for: "中文", token: token) == nil)
            #expect(archive.searchCandidates(for: "中，文", token: token) == nil)

            for query in [
                "", "中", "中文", "中，文", "中文、标点", "中文标点", "「中文」", "alpha，beta", " ALPHA,BETA ",
                "alphabeta", "ALPHA", "cafe", "CAFÉ", "abc", "１２３", "😀 ALPHA", "未命中",
            ] {
                let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let filter = HistoryFilter(search: search, contentType: nil, favoritesOnly: false, sourceName: nil,
                                           groupID: nil, sourceBundleIdentifier: nil, locale: search.isEmpty ? nil : .current)
                let expected = store.clips.filter(filter.includes)
                let actual = store.filtered(query: query, kind: nil, favoritesOnly: false)
                #expect(actual.map(\.id) == expected.map(\.id), "\(query)")
            }
        }
    }

    @Test func searchIndexUpgradesFromV1AndInvalidatesV2AfterDowngrade() async throws {
        try await withArchive { archive, _ in
            let clip = Clip(id: UUID(), payload: .text("中文，标点", rtf: nil, html: nil), date: .now)
            try archive.write(upserting: [clip], removing: [])
            let originalToken = try #require(try archive.loadLibrary(readOnly: true).searchToken)

            // Reproduce V1's rebuild of the shared tables and its fallback for this clip's full-width comma.
            try archive.withDatabase { db in
                try db.transaction {
                    try db.execute("""
                        DELETE FROM clip_search;
                        UPDATE clip_search_rows SET needs_scan = 1;
                        INSERT INTO clip_search (rowid, title, recognized_text, barcode_payloads, searchable_text, source_name)
                        SELECT slot, '', '', '', '', '' FROM clip_search_rows;
                        INSERT INTO metadata (key, content) VALUES ('clipSearchV1', 'old-token');
                        """)
                }
            }
            #expect(try archive.loadLibrary(readOnly: true).searchToken == nil)
            #expect(archive.searchCandidates(for: "未命中", token: originalToken) == nil)

            let store = ClipboardStore(board: nil, archive: archive)
            let token = try #require(store.searchToken)
            #expect(token != originalToken)
            try archive.withDatabase(readOnly: true) { db in
                try db.withStatement("SELECT key FROM metadata WHERE key IN ('clipSearchV1', 'clipSearchV2')") { statement in
                    try #require(try db.nextRow(statement))
                    let key = try #require(sqlite3_column_text(statement, 0))
                    #expect(String(cString: key) == "clipSearchV2")
                    #expect(try !db.nextRow(statement))
                }
            }
            #expect(archive.searchCandidates(for: "未命中", token: token) == [])
            #expect(archive.searchCandidates(for: "中文，标点", token: token) == [clip.id])
            #expect(store.filtered(query: "中文，标点", kind: nil, favoritesOnly: false).map(\.id) == [clip.id])
        }
    }

    private func imageBytes() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII="))
    }

    private func withArchive(_ body: @MainActor (ClipArchive, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HistoryStorageTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(ClipArchive(legacyURL: folder.appending(path: "History.plist")),
                       folder.appending(path: "History.sqlite3"))
    }

    private func withDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let status = sqlite3_open(url.path, &handle)
        defer { if let handle { sqlite3_close(handle) } }
        try #require(status == SQLITE_OK)
        return try body(#require(handle))
    }

    private func createOldLibrary(_ clips: [Clip], at url: URL) throws {
        try withDatabase(url) { db in
            let schema = """
                PRAGMA user_version = 1;
                CREATE TABLE clips (
                    position INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, date REAL NOT NULL, content BLOB NOT NULL
                );
                CREATE TABLE metadata (key TEXT NOT NULL PRIMARY KEY, content BLOB NOT NULL);
                """
            try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
            try #require(sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK)
            var handle: OpaquePointer?
            let status = sqlite3_prepare_v2(db, "INSERT INTO clips (id, date, content) VALUES (?, ?, ?)", -1, &handle, nil)
            defer { sqlite3_finalize(handle) }
            try #require(status == SQLITE_OK)
            let statement = try #require(handle)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            for clip in clips.reversed() {
                let bytes = try encoder.encode(clip)
                try #require(sqlite3_bind_text(statement, 1, clip.id.uuidString, -1, Database.transient) == SQLITE_OK)
                try #require(sqlite3_bind_double(statement, 2, clip.date.timeIntervalSinceReferenceDate) == SQLITE_OK)
                let bound = bytes.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, 3, $0.baseAddress, UInt64($0.count), Database.transient)
                }
                try #require(bound == SQLITE_OK)
                try #require(sqlite3_step(statement) == SQLITE_DONE)
                try #require(sqlite3_reset(statement) == SQLITE_OK)
            }
            try #require(sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK)
        }
    }

    private func blobCount(at url: URL) throws -> Int {
        try withDatabase(url) { db in
            var statement: OpaquePointer?
            let status = sqlite3_prepare_v2(db, "SELECT count(*) FROM clip_blobs", -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            try #require(status == SQLITE_OK)
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }
    }
}

extension HistoryStorageTests {
    @Test func syncExportStopsWhenAStoredImageIsMissing() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, _ in
            let clip = Clip(id: UUID(), payload: image.payload, date: .now, isFavorite: true)
            try archive.write(upserting: [clip], removing: [])
            let store = ClipboardStore(board: nil, archive: archive)
            var blobs = SyncBlobs()
            #expect(try store.syncLibrary().records(blobs: &blobs).clips.count == 1)

            // A row missing when the history loads stops every export, as reading the bytes did.
            try archive.withDatabase { db in try db.execute("DELETE FROM clip_blobs") }
            let reloaded = ClipboardStore(board: nil, archive: archive)
            blobs = SyncBlobs()
            #expect(throws: CocoaError.self) { try reloaded.syncLibrary().records(blobs: &blobs) }
            #expect(throws: CocoaError.self) { try reloaded.syncLibrary().records(blobs: &blobs) }
        }
    }

    @Test func syncedTextEditRefreshesDetectedContent() async throws {
        try await withArchive { archive, _ in
            let original = Clip(
                id: UUID(), payload: .text("#112233", rtf: nil, html: nil), date: .now, isFavorite: true
            )
            try archive.write(upserting: [original], removing: [])
            let store = ClipboardStore(board: nil, archive: archive)
            let before = store.detectionCache.result(for: try #require(store.clips.first))

            var edited = original
            edited.payload = .text("#AABBCC", rtf: nil, html: nil)
            edited.modifiedAt = original.date.addingTimeInterval(60)
            var blobs = SyncBlobs()
            let record = try #require(SyncClip(edited, blobs: &blobs))
            store.applySync(SyncRecords(clips: [record]), blobs: blobs.data)

            let synced = try #require(store.clips.first)
            #expect(synced.storedPayload == edited.storedPayload)
            let after = store.detectionCache.result(for: synced)
            #expect(after == ContentDetector.detect("#AABBCC", sourceBundleIdentifier: nil))
            #expect(after != before)
        }
    }
}

extension HistoryStorageTests {
    @Test func writerConnectionKeepsReadOnlyReadersWorkingWhileOpenAndAfterClose() async throws {
        try await withArchive { archive, databaseURL in
            var store: ClipboardStore? = ClipboardStore(board: nil, archive: archive)
            let first = try #require(store?.createSnippet(title: "", content: "first save", in: nil))
            store?.flush()
            let mode = try withDatabase(databaseURL) { db -> String in
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                try #require(sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK)
                try #require(sqlite3_step(statement) == SQLITE_ROW)
                return String(cString: try #require(sqlite3_column_text(statement, 0)))
            }
            #expect(mode == "delete")

            // A read-only reader (the MCP process) sees each save while the app's connection stays open.
            let second = try #require(store?.createSnippet(title: "", content: "second save", in: nil))
            store?.flush()
            #expect(try archive.load(readOnly: true).clips.map(\.id) == [second.id, first.id])

            // And after the app has closed it.
            store = nil
            #expect(try archive.load(readOnly: true).clips.map(\.id) == [second.id, first.id])
            #expect(ClipboardStore(board: nil, archive: archive).clips.map(\.id) == [second.id, first.id])
        }
    }

    @Test func writerReturnsAWALArchiveToTheRollbackJournal() async throws {
        try await withArchive { archive, databaseURL in
            try archive.write(upserting: [Clip(id: UUID(), payload: .text("wal", rtf: nil, html: nil), date: .now)], removing: [])
            try withDatabase(databaseURL) { db in
                try #require(sqlite3_exec(db, "PRAGMA journal_mode = WAL", nil, nil, nil) == SQLITE_OK)
            }
            let store = ClipboardStore(board: nil, archive: archive)
            _ = try #require(store.createSnippet(title: "", content: "after", in: nil))
            store.flush()
            #expect(try archive.load(readOnly: true).clips.count == 2)
        }
    }

    @Test func writerRecreatesAHistoryFileRemovedWhileOpen() async throws {
        try await withArchive { archive, databaseURL in
            let store = ClipboardStore(board: nil, archive: archive)
            _ = try #require(store.createSnippet(title: "", content: "before removal", in: nil))
            store.flush()
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: databaseURL.path + suffix)
            }
            let after = try #require(store.createSnippet(title: "", content: "after removal", in: nil))
            store.flush()
            #expect(store.storageError == nil)
            #expect(try archive.load(readOnly: true).clips.map(\.id) == [after.id])
        }
    }

    @Test func deletedImageCardUndoesWithItsBytesAfterTheRowIsGone() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, _ in
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.recordCapture(Clip(id: UUID(), payload: image.payload, date: .now)))
            store.flush()
            let saved = try #require(store.clips.first)

            let deletion = try #require(store.remove(saved.id))
            store.flush()
            #expect(try archive.withDatabase(readOnly: true) { db in
                try db.withStatement("SELECT count(*) FROM clip_blobs") { statement in
                    _ = try db.nextRow(statement)
                    return sqlite3_column_int(statement, 0)
                }
            } == 0)
            #expect(try deletion.clip.readPayload() == image.payload)

            #expect(store.restore(deletion))
            store.flush()
            let reloaded = ClipboardStore(board: nil, archive: archive)
            #expect(try reloaded.clips.first?.readPayload() == image.payload)
        }
    }
}

extension HistoryStorageTests {
    @Test func imageTableUpgradesFromWithoutRowIDAndKeepsOlderStatementsWorking() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let card = Clip(id: UUID(), payload: image.payload, date: .now)
            try archive.write(upserting: [card], removing: [])
            // Rebuild the table the way the first release declared it.
            try archive.withDatabase { db in
                try db.transaction {
                    try db.execute("""
                        CREATE TABLE old_blobs (
                            id TEXT NOT NULL REFERENCES clips(id) ON DELETE CASCADE, kind TEXT NOT NULL,
                            digest TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY (id, kind)
                        ) WITHOUT ROWID;
                        INSERT INTO old_blobs SELECT * FROM clip_blobs;
                        DROP TABLE clip_blobs;
                        ALTER TABLE old_blobs RENAME TO clip_blobs;
                        """)
                }
            }
            @MainActor func schema() throws -> String {
                try withDatabase(databaseURL) { db in
                    var statement: OpaquePointer?
                    defer { sqlite3_finalize(statement) }
                    try #require(sqlite3_prepare_v2(
                        db, "SELECT sql FROM sqlite_master WHERE name = 'clip_blobs'", -1, &statement, nil
                    ) == SQLITE_OK)
                    try #require(sqlite3_step(statement) == SQLITE_ROW)
                    return String(cString: try #require(sqlite3_column_text(statement, 0)))
                }
            }
            #expect(try schema().contains("WITHOUT ROWID"))

            let store = ClipboardStore(board: nil, archive: archive)
            store.flush()
            #expect(try !schema().contains("WITHOUT ROWID"))
            let loaded = try #require(store.clips.first)
            #expect(try loaded.readPayload() == image.payload)
            #expect(try blobCount(at: databaseURL) == 1)

            // The statements older builds run against the table still work: a keyed insert that ignores
            // duplicates, and the cascade when a card is deleted.
            try archive.withDatabase { db in
                try db.execute("""
                    INSERT INTO clip_blobs (id, kind, digest, data) VALUES ('\(card.id.uuidString)', 'image', 'x', X'00')
                    ON CONFLICT(id, kind) DO NOTHING
                    """)
            }
            #expect(try loaded.readPayload() == image.payload)
            _ = store.remove(card.id, keepingForUndo: false)
            store.flush()
            #expect(try blobCount(at: databaseURL) == 0)
        }
    }

    @Test func newArchivesCreateTheRowIDImageTable() async throws {
        try await withArchive { archive, databaseURL in
            try archive.write(upserting: [Clip(id: UUID(), payload: .text("新库", rtf: nil, html: nil), date: .now)], removing: [])
            let sql = try withDatabase(databaseURL) { db -> String in
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                try #require(sqlite3_prepare_v2(
                    db, "SELECT sql FROM sqlite_master WHERE name = 'clip_blobs'", -1, &statement, nil
                ) == SQLITE_OK)
                try #require(sqlite3_step(statement) == SQLITE_ROW)
                return String(cString: try #require(sqlite3_column_text(statement, 0)))
            }
            #expect(!sql.contains("WITHOUT ROWID"))
        }
    }
}

extension HistoryStorageTests {
    @Test func deletionWaitsUntilItsImageIsKeptForUndo() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.recordCapture(Clip(id: UUID(), payload: image.payload, date: .now)))
            store.flush()
            let saved = try #require(store.clips.first)

            // Another connection holds the file, so the writer cannot read the image before deleting it.
            var blocker: OpaquePointer?
            try #require(sqlite3_open(databaseURL.path, &blocker) == SQLITE_OK)
            try #require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            let deletion = try #require(store.remove(saved.id))
            try await Self.waitForFailedSave(store)
            sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil)
            sqlite3_close(blocker)
            #expect(try blobCount(at: databaseURL) == 1)

            store.flush()
            #expect(try blobCount(at: databaseURL) == 0)
            #expect(try deletion.clip.readPayload() == image.payload)
            #expect(store.restore(deletion))
            store.flush()
            #expect(try ClipboardStore(board: nil, archive: archive).clips.first?.readPayload() == image.payload)
        }
    }
}

extension HistoryStorageTests {
    /// Waits for a save blocked by another connection to give up without holding the main actor,
    /// which a blocking `flush()` would do for every test running alongside.
    @MainActor static func waitForFailedSave(_ store: ClipboardStore) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while store.storageError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(store.storageError != nil)
    }

    @Test func unreadableImageNeverHoldsUpLaterSaves() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.recordCapture(Clip(id: UUID(), payload: image.payload, date: .now)))
            store.flush()
            let saved = try #require(store.clips.first)
            // The stored bytes no longer match the recorded length, so reading them fails for good.
            try archive.withDatabase { db in try db.execute("UPDATE clip_blobs SET data = X'00'") }

            _ = try #require(store.remove(saved.id))
            let later = try #require(store.createSnippet(title: "", content: "之后的保存", in: nil))
            store.flush()
            #expect(try archive.load(readOnly: true, materializingImages: false).clips.map(\.id) == [later.id])
            #expect(try blobCount(at: databaseURL) == 0)
        }
    }

    @Test func undoneDeletionDropsItsPendingImageCopy() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.recordCapture(Clip(id: UUID(), payload: image.payload, date: .now)))
            store.flush()
            let saved = try #require(store.clips.first)

            var blocker: OpaquePointer?
            try #require(sqlite3_open(databaseURL.path, &blocker) == SQLITE_OK)
            try #require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            let deletion = try #require(store.remove(saved.id))
            try await Self.waitForFailedSave(store)
            #expect(store.restore(deletion))
            sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil)
            sqlite3_close(blocker)

            // With the image row now unreadable, a leftover copy job for the restored card would fail every save.
            try archive.withDatabase { db in try db.execute("UPDATE clip_blobs SET data = X'00'") }
            let later = try #require(store.createSnippet(title: "", content: "撤销之后", in: nil))
            store.flush()
            #expect(try archive.load(readOnly: true, materializingImages: false).clips.map(\.id) == [later.id, saved.id])
            #expect(try blobCount(at: databaseURL) == 1)
        }
    }

    @Test func restoringACardWhoseImageIsGoneNeverHoldsUpLaterSaves() async throws {
        let image = ClipImage(data: try imageBytes(), format: UTType.png.identifier)
        try await withArchive { archive, databaseURL in
            let store = ClipboardStore(board: nil, archive: archive)
            #expect(store.recordCapture(Clip(id: UUID(), payload: image.payload, date: .now)))
            store.flush()
            let saved = try #require(store.clips.first)
            // The bytes cannot be read when the card is deleted, so undo has no image to bring back.
            try archive.withDatabase { db in try db.execute("UPDATE clip_blobs SET data = X'00'") }
            let deletion = try #require(store.remove(saved.id))
            store.flush()
            #expect(try blobCount(at: databaseURL) == 0)

            #expect(store.restore(deletion))
            store.flush()
            let later = try #require(store.createSnippet(title: "", content: "恢复之后", in: nil))
            store.flush()
            #expect(try archive.load(readOnly: true, materializingImages: false).clips.map(\.id) == [later.id])

            let deadline = ContinuousClock.now + .seconds(2)
            while store.clips.contains(where: { $0.id == saved.id }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!store.clips.contains { $0.id == saved.id })
            #expect(store.storageError == nil)
        }
    }
}
