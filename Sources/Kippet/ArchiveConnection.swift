import Foundation
import SQLite3

/// The archive writer's read-write connection, kept open between saves instead of reopened for each.
/// Confined to the writer's serial queue.
final class ArchiveConnection {
    private let archive: ClipArchive
    private var handle: OpaquePointer?

    init(archive: ClipArchive) {
        self.archive = archive
    }

    deinit { close() }

    func use<T>(_ body: (Database) throws -> T) throws -> T {
        // A history file deleted or replaced on disk gets a fresh connection, as reopening for each save did.
        if hasMoved { close() }
        if handle == nil { try open() }
        guard let handle else { throw ArchiveError.database("No archive connection") }
        do {
            return try body(Database(handle: handle))
        } catch {
            // Start the next save from a clean connection.
            close()
            throw error
        }
    }

    func close() {
        if let handle { sqlite3_close(handle) }
        handle = nil
    }

    /// Whether the open file is no longer the one at the archive's path, as SQLite itself sees it.
    private var hasMoved: Bool {
        guard let handle else { return false }
        var moved: Int32 = 0
        return sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &moved) != SQLITE_OK || moved != 0
    }

    private func open() throws {
        let handle = try archive.openDatabase()
        // A failed upgrade rolls back and the old table keeps working; the next launch tries again.
        if (try? Database(handle: handle).upgradeBlobTable()) == true {
            // Return the old table's pages to the disk instead of keeping them as free space in the file.
            _ = sqlite3_exec(handle, "VACUUM", nil, nil, nil)
        }
        // Keep the rollback journal. The system SQLite cannot open a WAL file read-only once the app has
        // closed it, which would leave the MCP server unable to read history while Kippet is not running.
        _ = sqlite3_exec(handle, "PRAGMA journal_mode = DELETE", nil, nil, nil)
        self.handle = handle
    }
}
