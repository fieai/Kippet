import Foundation

final class ArchiveWriter: @unchecked Sendable {
    struct Outcome: Sendable {
        let succeeded: Bool
        /// Cards left out of the save because their images can no longer be read.
        let dropped: [Clip]
    }

    private let archive: ClipArchive
    private let queue = DispatchQueue(label: "Kippet.archive", qos: .utility)
    private let connection: ArchiveConnection
    // Pending changes belong to the serial writer queue and survive a failed transaction.
    private var upserts: [Clip.ID: Clip] = [:]
    private var deletions: Set<Clip.ID> = []
    private var groups: [ClipGroup]?
    private var order: [Clip.ID]?
    private var tombstones: [SyncTombstone]?
    private var searchToken: String?
    private var preserving: [Clip] = []

    init(archive: ClipArchive) {
        self.archive = archive
        connection = ArchiveConnection(archive: archive)
    }

    func save(
        upserting: [Clip], removing: [Clip.ID], groups: [ClipGroup]?, currentOrder: [Clip.ID]?, restoringOrder: Bool,
        tombstones: [SyncTombstone]?, searchToken: String?, preserving: [Clip] = [],
        completion: @escaping @Sendable (ArchiveWriter.Outcome) -> Void
    ) {
        queue.async {
            self.preserving += preserving
            for clip in upserting {
                self.upserts[clip.id] = clip
                self.deletions.remove(clip.id)
            }
            for id in removing {
                self.upserts.removeValue(forKey: id)
                self.deletions.insert(id)
            }
            if let groups { self.groups = groups }
            if let tombstones { self.tombstones = tombstones }
            if let searchToken { self.searchToken = searchToken }
            if let currentOrder, restoringOrder || self.order != nil { self.order = currentOrder }
            completion(self.commit())
        }
    }

    /// Opens the connection in the background, running one-time upgrades before the first save needs it.
    func prepare() {
        queue.async {
            guard FileManager.default.fileExists(atPath: self.archive.databaseURL.path) else { return }
            _ = try? self.connection.use { _ in }
        }
    }

    func flush() {
        queue.sync { _ = commit() }
    }

    private func commit() -> Outcome {
        var dropped: [Clip] = []
        guard !upserts.isEmpty || !deletions.isEmpty || groups != nil || tombstones != nil else {
            return Outcome(succeeded: true, dropped: [])
        }
        do {
            // Undo needs the images of deleted cards, so copy them off the main thread before their rows go.
            // A read blocked by another connection keeps the whole save pending, as a failed transaction does,
            // so the deletion never commits without them. A restored card no longer needs its copy.
            preserving.removeAll { !deletions.contains($0.id) }
            for clip in preserving {
                try clip.stageStoredBlobs { kind, reference in
                    try connection.use { db in
                        do {
                            return try archive.readBlob(id: clip.id, kind: kind, reference: reference, in: db)
                        } catch where !db.isBusy {
                            // A missing or unreadable image cannot be kept, as before; never let it hold up saves.
                            throw CocoaError(.fileReadCorruptFile)
                        }
                    }
                }
            }
            preserving.removeAll()
            // A card whose image row is gone, such as one restored after its bytes could not be kept,
            // can never be written. Leave it out instead of failing this and every later save.
            dropped = try connection.use { db in try db.clipsMissingBlobs(Array(upserts.values)) }
            for clip in dropped { upserts.removeValue(forKey: clip.id) }
            let newestFirst = upserts.values.sorted { $0.date > $1.date }
            try archive.write(
                upserting: newestFirst, removing: Array(deletions), groups: groups, order: order, tombstones: tombstones,
                searchToken: searchToken ?? UUID().uuidString, connection: connection
            )
            upserts.removeAll()
            deletions.removeAll()
            groups = nil
            order = nil
            tombstones = nil
            searchToken = nil
            return Outcome(succeeded: true, dropped: dropped)
        } catch {
            return Outcome(succeeded: false, dropped: dropped)
        }
    }
}
