import Foundation
import ImageIO

enum ClipBlobKind: String, CaseIterable, Sendable {
    case image, snapshot
}

struct ClipImageReference: Codable, Equatable, Sendable {
    let format: String
    let byteCount: Int
    let digest: SyncBlob
    let width: Int?
    let height: Int?

    init(_ image: ClipImage) {
        format = image.format
        byteCount = image.data.count
        digest = SyncBlob(image.data)
        let source = CGImageSourceCreateWithData(image.data as CFData, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
        width = properties?[kCGImagePropertyPixelWidth] as? Int
        height = properties?[kCGImagePropertyPixelHeight] as? Int
    }
}

// The writer and current card share the bytes until SQLite commits them.
final class ClipBlobSource: @unchecked Sendable {
    let archive: ClipArchive
    private let lock = NSLock()
    private var pending: [ClipBlobKind: Data]
    // Stored rows never change for a given digest, so one successful check holds for this run.
    private var verified: Set<String> = []

    init(archive: ClipArchive, pending: [ClipBlobKind: Data] = [:]) {
        self.archive = archive
        self.pending = pending
    }

    func staged(_ kind: ClipBlobKind) -> Data? {
        lock.withLock { pending[kind] }
    }

    func isVerified(_ kind: ClipBlobKind, _ reference: ClipImageReference) -> Bool {
        lock.withLock { verified.contains("\(kind.rawValue)/\(reference.digest.hash)") }
    }

    func markVerified(_ kind: ClipBlobKind, _ reference: ClipImageReference) {
        _ = lock.withLock { verified.insert("\(kind.rawValue)/\(reference.digest.hash)") }
    }

    func stage(_ kind: ClipBlobKind, _ data: Data) {
        lock.withLock { pending[kind] = data }
    }

    func didPersist() {
        lock.withLock { pending.removeAll() }
    }
}

extension Clip {
    func readPayload() throws -> ClipPayload {
        guard let imageBlob else { return storedPayload }
        return .image(try readBlob(.image, imageBlob), format: imageBlob.format)
    }

    func readImageSnapshot() throws -> ClipImage? {
        guard let snapshotBlob else { return imageSnapshot }
        return ClipImage(data: try readBlob(.snapshot, snapshotBlob), format: snapshotBlob.format)
    }

    func readPreviewImage() throws -> ClipImage? {
        if let snapshot = try readImageSnapshot() { return snapshot }
        guard case let .image(data, format) = try readPayload() else { return nil }
        return ClipImage(data: data, format: format)
    }

    var previewImageFormat: String? {
        guard hasPreviewImage else { return nil }
        if let format = snapshotBlob?.format ?? imageSnapshot?.format ?? imageBlob?.format { return format }
        if case let .image(_, format) = storedPayload { return format }
        return nil
    }

    func materializedImages() throws -> Clip {
        guard imageBlob != nil || snapshotBlob != nil else { return self }
        var copy = self
        copy.storedPayload = try readPayload()
        copy.imageSnapshot = try readImageSnapshot()
        copy.imageBlob = nil
        copy.snapshotBlob = nil
        copy.blobSource = nil
        return copy
    }

    func hasSamePreviewImage(as other: Clip) -> Bool {
        if let reference = snapshotBlob ?? imageBlob {
            return reference == (other.snapshotBlob ?? other.imageBlob)
        }
        return other.imageBlob == nil && other.snapshotBlob == nil && previewPayload == other.previewPayload
    }

    /// Throws when an externalized image of these clips is neither staged nor stored in its archive.
    static func checkStoredBlobs(_ clips: [Clip]) throws {
        typealias Check = (source: ClipBlobSource, blob: ClipArchive.StoredBlob)
        var batches: [String: (archive: ClipArchive, checks: [Check])] = [:]
        for clip in clips {
            for kind in ClipBlobKind.allCases {
                guard let reference = kind == .image ? clip.imageBlob : clip.snapshotBlob else { continue }
                guard let source = clip.blobSource else { throw CocoaError(.fileReadNoSuchFile) }
                if source.staged(kind) != nil || source.isVerified(kind, reference) { continue }
                let check = (source, ClipArchive.StoredBlob(id: clip.id, kind: kind, reference: reference))
                batches[source.archive.databaseURL.path, default: (source.archive, [])].checks.append(check)
            }
        }
        // SQLite reads a whole image row even to check it, so each image is checked once per run.
        for batch in batches.values {
            if try !batch.archive.hasBlobs(batch.checks.map(\.blob)) {
                // A card deleted and restored at once can be between the two saves: its bytes are staged
                // by then, or its row is back. Look again one at a time before reporting a missing image.
                for check in batch.checks where check.source.staged(check.blob.kind) == nil {
                    guard try batch.archive.hasBlobs([check.blob]) else { throw CocoaError(.fileReadNoSuchFile) }
                }
            }
            for check in batch.checks { check.source.markVerified(check.blob.kind, check.blob.reference) }
        }
    }

    /// A copy for undo whose images stay readable after the card's rows are deleted. The writer stages
    /// their bytes off the main thread (`stageStoredBlobs`) before it deletes them.
    func preservedForUndo() -> Clip {
        guard imageBlob != nil || snapshotBlob != nil, let blobSource else { return self }
        var copy = self
        var pending: [ClipBlobKind: Data] = [:]
        for kind in ClipBlobKind.allCases { pending[kind] = blobSource.staged(kind) }
        copy.blobSource = ClipBlobSource(archive: blobSource.archive, pending: pending)
        return copy
    }

    func stageStoredBlobs(reading read: (ClipBlobKind, ClipImageReference) throws -> Data) throws {
        guard let blobSource else { return }
        for kind in ClipBlobKind.allCases {
            guard let reference = kind == .image ? imageBlob : snapshotBlob, blobSource.staged(kind) == nil else { continue }
            do {
                blobSource.stage(kind, try read(kind, reference))
            } catch is CocoaError {
                // The row is missing or unreadable, so there is nothing left to keep for undo.
                continue
            }
        }
    }

    private func readBlob(_ kind: ClipBlobKind, _ reference: ClipImageReference) throws -> Data {
        guard let blobSource else { throw CocoaError(.fileReadNoSuchFile) }
        if let data = blobSource.staged(kind) { return data }
        do {
            return try blobSource.archive.readBlob(id: id, kind: kind, reference: reference)
        } catch {
            // The writer may have staged the bytes and deleted the row while this read was under way.
            if let data = blobSource.staged(kind) { return data }
            throw error
        }
    }
}
