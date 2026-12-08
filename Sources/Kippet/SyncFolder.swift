import Darwin
import Foundation
import os

final class SyncFolder: Sendable {
    let selected: URL
    let deviceID: UUID
    private let verifiedBlobs = OSAllocatedUnfairLock(initialState: [SyncBlob: BlobFile]())

    init(selected: URL, deviceID: UUID) {
        self.selected = selected
        self.deviceID = deviceID
    }

    private struct BlobFile: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: timespec
        // An in-place edit can preserve size and restore mtime, but still changes ctime.
        let changed: timespec

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec
            changed = info.st_ctimespec
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size &&
            lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
            lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }

    private var devices: URL {
        root.appending(path: "devices", directoryHint: .isDirectory)
    }

    private var root: URL { selected.appending(path: LegacyMigration.syncFolderName, directoryHint: .isDirectory) }

    private var own: URL { devices.appending(path: deviceID.uuidString, directoryHint: .isDirectory) }
    private var ownBlobs: URL { own.appending(path: "blobs", directoryHint: .isDirectory) }

    struct ReadResult: Sendable {
        let records: SyncRecords
        let blobs: SyncBlobs
        let peers: [SyncState.Device]
        let watchDirectories: [URL]
    }

    func read(local: SyncLibrary, device: SyncState.Device) throws -> ReadResult {
        let manager = FileManager.default
        try checkSelectedFolder()
        try manager.createDirectory(at: devices, withIntermediateDirectories: true)
        let entries = try manager.contentsOfDirectory(
            at: devices, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        let peerFolders = entries.filter {
            guard let id = UUID(uuidString: $0.lastPathComponent), id != deviceID,
                  (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
            return true
        }
        let states = peerFolders.compactMap { folder -> SyncState? in
            guard let data = Self.readAvailable(folder.appending(path: "state.json")),
                  let state = try? SyncState.decode(data),
                  state.device.id == UUID(uuidString: folder.lastPathComponent) else { return nil }
            return state
        }
        var blobs = SyncBlobs()
        let ownState = SyncState(device: device, records: try local.records(blobs: &blobs))
        let merged = SyncMerge.merge(states + [ownState], now: device.updatedAt, privateIDs: local.privateIDs)
        let existing = Dictionary(uniqueKeysWithValues: local.clips.map { ($0.id, $0) })
        let needed = Set(merged.clips.flatMap { $0.blobsNeeded(existing: existing[$0.id]) })
        let peerBlobs = peerFolders.map { $0.appending(path: "blobs", directoryHint: .isDirectory) }
        for blob in needed where blobs.data[blob] == nil {
            var localError: (any Error)?
            do {
                if let data = try readOwnBlob(blob) ?? blobs.load(blob) {
                    blobs.data[blob] = data
                    continue
                }
            } catch {
                // A peer may still hold a valid copy of an unreadable local image.
                localError = error
            }
            for folder in peerBlobs {
                guard let data = Self.readAvailable(folder.appending(path: blob.hash)),
                      SyncBlob(data) == blob else { continue }
                blobs.data[blob] = data
                break
            }
            if let localError, blobs.data[blob] == nil { throw localError }
        }
        return ReadResult(
            records: merged, blobs: blobs, peers: states.map(\.device),
            watchDirectories: [selected, devices] + peerFolders + peerBlobs
        )
    }

    func write(_ records: SyncRecords, blobs: SyncBlobs, device: SyncState.Device, force: Bool = false) throws {
        let manager = FileManager.default
        try checkSelectedFolder()
        try manager.createDirectory(at: ownBlobs, withIntermediateDirectories: true)
        let references = Set(records.clips.flatMap(\.payload.blobs))
        verifiedBlobs.withLock { $0 = $0.filter { references.contains($0.key) } }
        var available: Set<SyncBlob> = []
        for blob in references {
            if hasOwnBlob(blob) {
                available.insert(blob)
            } else if let data = try blobs.load(blob) {
                try data.write(to: ownBlobs.appending(path: blob.hash), options: .atomic)
                _ = readOwnBlob(blob)
                available.insert(blob)
            }
        }

        var ready = records
        // A partial card stays in the local archive and in its source manifest until its blobs arrive.
        ready.clips.removeAll { !available.isSuperset(of: $0.payload.blobs) }
        let url = own.appending(path: "state.json")
        if !force, let old = Self.readAvailable(url).flatMap({ try? SyncState.decode($0) }),
           old.device.id == device.id, old.device.name == device.name, old.records == ready { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(SyncState(device: device, records: ready)).write(to: url, options: .atomic)
    }

    private func hasOwnBlob(_ blob: SyncBlob) -> Bool {
        let url = ownBlobs.appending(path: blob.hash)
        guard Self.isDownloaded(url), let file = BlobFile(url) else {
            verifiedBlobs.withLock { $0[blob] = nil }
            return false
        }
        if verifiedBlobs.withLock({ $0[blob] == file }) { return true }
        return readOwnBlob(blob, at: url, file: file) != nil
    }

    private func readOwnBlob(_ blob: SyncBlob) -> Data? {
        let url = ownBlobs.appending(path: blob.hash)
        guard Self.isDownloaded(url), let file = BlobFile(url) else { return nil }
        return readOwnBlob(blob, at: url, file: file)
    }

    private func readOwnBlob(_ blob: SyncBlob, at url: URL, file: BlobFile) -> Data? {
        let data = (try? Data(contentsOf: url)).flatMap { SyncBlob($0) == blob ? $0 : nil }
        let verified = data != nil && BlobFile(url) == file
        verifiedBlobs.withLock { $0[blob] = verified ? file : nil }
        return verified ? data : nil
    }

    private func checkSelectedFolder() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: selected]) }
        LegacyMigration.adoptLegacySyncFolder(in: selected)
    }

    private static func readAvailable(_ url: URL) -> Data? {
        guard isDownloaded(url) else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func isDownloaded(_ url: URL) -> Bool {
        let manager = FileManager.default
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus == .notDownloaded {
            try? manager.startDownloadingUbiquitousItem(at: url)
            return false
        }
        let placeholder = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).icloud")
        if manager.fileExists(atPath: placeholder.path) {
            do {
                try manager.startDownloadingUbiquitousItem(at: url)
            } catch {
                try? manager.startDownloadingUbiquitousItem(at: placeholder)
            }
            return false
        }
        return true
    }
}
