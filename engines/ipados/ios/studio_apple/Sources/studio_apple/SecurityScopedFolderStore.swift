import CryptoKit
import Foundation

/// User-picked Files folders remain native capabilities, never external Dart paths.
/// One utility worker bounds copying/coordination. Each operation acquires and
/// releases its own security scope and cooperates with the selected File Provider.
final class SecurityScopedFolderStore {
    private let worker = DispatchQueue(label: "media.workspace.scoped-folder", qos: .utility)
    private let lock = NSLock()
    private var operations: [String: CopyControl] = [:]
    private let event: ([String: Any]) -> Void
    private let manager = FileManager.default
    private var stateRoot: URL {
        manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FolderProvider", isDirectory: true)
    }

    init(event: @escaping ([String: Any]) -> Void) { self.event = event }

    var hasActiveCopies: Bool {
        lock.lock(); defer { lock.unlock() }; return !operations.isEmpty
    }

    func makeBookmark(for pickedURL: URL) throws -> [String: Any] {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        guard scoped || isAppOwned(pickedURL) else { throw FolderFailure.permission }
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
        let values = try pickedURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .localizedNameKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw FolderFailure.invalidKey }
        let id = UUID().uuidString
        let bookmark = try pickedURL.bookmarkData(options: .minimalBookmark,
            includingResourceValuesForKeys: nil, relativeTo: nil)
        try manager.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        try protectedWrite(bookmark, to: stateRoot.appendingPathComponent(id + ".bookmark"))
        let name = values.localizedName ?? pickedURL.lastPathComponent
        let descriptor: [String: Any] = ["schemaVersion": 1, "bookmarkId": id, "name": name]
        try protectedWrite(JSONSerialization.data(withJSONObject: descriptor),
            to: stateRoot.appendingPathComponent(id + ".json"))
        return ["bookmarkId": id, "name": name]
    }

    func destinations() throws -> [[String: Any]] {
        guard manager.fileExists(atPath: stateRoot.path) else { return [] }
        return try manager.contentsOfDirectory(at: stateRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .compactMap { file in
                guard let bytes = try? Data(contentsOf: file),
                      let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      value["schemaVersion"] as? Int == 1,
                      let id = value["bookmarkId"] as? String, UUID(uuidString: id) != nil,
                      let name = value["name"] as? String else { return nil }
                return ["bookmarkId": id, "name": name]
            }
    }

    func list(bookmarkId: String, path: String = "") async throws -> [[String: Any]] {
        try await perform {
            try self.withScope(bookmarkId) { root in
                let folder = try self.remoteURL(root: root, key: path, allowRoot: true)
                return try self.coordinatedRead(folder) { coordinated in
                    try self.manager.contentsOfDirectory(at: coordinated,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                        .filter { !$0.lastPathComponent.contains(".media-workspace-") }
                        .compactMap { child in
                            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                            guard values.isSymbolicLink != true else { return nil }
                            let key = path.isEmpty ? child.lastPathComponent : path + "/" + child.lastPathComponent
                            return ["key": key, "name": child.lastPathComponent,
                                    "isDirectory": values.isDirectory == true,
                                    "bytes": values.fileSize ?? 0]
                        }
                }
            }
        }
    }

    func stat(bookmarkId: String, key: String, includeHash: Bool = false) async throws -> [String: Any] {
        try await perform {
            try self.withScope(bookmarkId) { root in
                let file = try self.remoteURL(root: root, key: key)
                guard self.manager.fileExists(atPath: file.path) else { return ["exists": false] }
                return try self.coordinatedRead(file) { coordinated in
                    let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true else { throw FolderFailure.invalidKey }
                    var result: [String: Any] = ["exists": true, "key": key, "bytes": values.fileSize ?? 0]
                    if includeHash { result["sha256"] = try self.hash(coordinated, control: nil) }
                    return result
                }
            }
        }
    }

    func readMetadata(bookmarkId: String, key: String, maxBytes: Int = 1_048_576) async throws -> Data {
        guard maxBytes > 0, maxBytes <= 1_048_576 else { throw FolderFailure.invalidKey }
        return try await perform {
            try self.withScope(bookmarkId) { root in
                let file = try self.remoteURL(root: root, key: key)
                return try self.coordinatedRead(file) { coordinated in
                    let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true, let size = values.fileSize, size <= maxBytes else {
                        throw FolderFailure.metadataTooLarge
                    }
                    let handle = try FileHandle(forReadingFrom: coordinated)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: maxBytes + 1) ?? Data()
                    guard bytes.count <= maxBytes else { throw FolderFailure.metadataTooLarge }
                    return bytes
                }
            }
        }
    }

    func uploadFile(operationId: String, bookmarkId: String, localPath: String,
                    key: String, expectedSha256: String, bytesPerSecond: Int? = nil) async throws -> [String: Any] {
        try await copy(operationId: operationId, bookmarkId: bookmarkId, localPath: localPath,
            key: key, expectedSha256: expectedSha256, upload: true, bytesPerSecond: bytesPerSecond)
    }

    func downloadFile(operationId: String, bookmarkId: String, key: String,
                      localPath: String, expectedSha256: String, bytesPerSecond: Int? = nil) async throws -> [String: Any] {
        try await copy(operationId: operationId, bookmarkId: bookmarkId, localPath: localPath,
            key: key, expectedSha256: expectedSha256, upload: false, bytesPerSecond: bytesPerSecond)
    }

    func cancel(operationId: String) {
        lock.lock(); let control = operations[operationId]; lock.unlock()
        control?.cancel()
    }

    private func copy(operationId: String, bookmarkId: String, localPath: String, key: String,
                      expectedSha256: String, upload: Bool, bytesPerSecond: Int?) async throws -> [String: Any] {
        guard UUID(uuidString: operationId) != nil, expectedSha256.count == 64,
              expectedSha256.allSatisfy({ "0123456789abcdefABCDEF".contains($0) }),
              bytesPerSecond == nil || bytesPerSecond! > 0 else { throw FolderFailure.invalidKey }
        let control = CopyControl()
        try register(operationId, control: control)
        defer { unregister(operationId) }
        return try await perform {
            try control.check()
            return try self.withScope(bookmarkId) { root in
                let local = try self.localURL(path: localPath, mustExist: upload)
                let remote = try self.remoteURL(root: root, key: key)
                let source = upload ? local : remote
                let destinationRoot = upload ? root : local.deletingLastPathComponent()
                if !upload { try self.manager.createDirectory(at: destinationRoot, withIntermediateDirectories: true) }
                let coordinator = NSFileCoordinator(filePresenter: nil)
                control.setCoordinator(coordinator)
                self.event(["type": "folderProgress", "operationId": operationId,
                    "bytes": 0, "phase": "waitingForProvider"])
                var coordinationError: NSError?
                var copied: Result<[String: Any], Error>?
                coordinator.coordinate(readingItemAt: source, options: [],
                    writingItemAt: destinationRoot, options: [], error: &coordinationError) { actualSource, actualRoot in
                    copied = Result {
                        try control.check()
                        let destination = upload
                            ? try self.remoteURL(root: actualRoot, key: key, createParents: true)
                            : actualRoot.appendingPathComponent(local.lastPathComponent)
                        // Coordinator-returned URLs are authoritative. Revalidate local targets.
                        if !upload { _ = try self.localURL(path: destination.path, mustExist: false) }
                        return try self.copyBytes(source: actualSource, destination: destination,
                            operationId: operationId, bookmarkId: bookmarkId, key: key,
                            expected: expectedSha256.lowercased(), upload: upload,
                            control: control, bytesPerSecond: bytesPerSecond)
                    }
                }
                if let coordinationError { throw coordinationError }
                guard let copied else { throw FolderFailure.permission }
                return try copied.get()
            }
        }
    }

    private func copyBytes(source: URL, destination: URL, operationId: String, bookmarkId: String,
                           key: String, expected: String, upload: Bool, control: CopyControl,
                           bytesPerSecond: Int?) throws -> [String: Any] {
        let sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey])
        guard sourceValues.isRegularFile == true, sourceValues.isSymbolicLink != true,
              let count = sourceValues.fileSize, count >= 0 else { throw FolderFailure.missing }
        let total = UInt64(count)
        if manager.fileExists(atPath: destination.path) {
            let existingBytes = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard existingBytes == count else { throw FolderFailure.conflict }
            guard try hash(destination, control: control) == expected else { throw FolderFailure.conflict }
            progress(operationId, bytes: total, total: total, phase: "completed", confirmed: total)
            return result(key: key, bytes: total, hash: expected, resumed: total, reused: true)
        }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(
            "." + destination.lastPathComponent + ".media-workspace-" + operationId + ".partial")
        let journalURL = stateRoot.appendingPathComponent("transfer-" + operationId + ".json")
        let identity = Journal(schemaVersion: 1, operationId: operationId, bookmarkId: bookmarkId,
            key: key, upload: upload, expectedSha256: expected, sourceBytes: total,
            sourceModified: sourceValues.contentModificationDate?.timeIntervalSince1970,
            committedBytes: 0)
        var journal = identity
        if manager.fileExists(atPath: journalURL.path) {
            journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
            guard journal.sameSource(as: identity), journal.committedBytes <= total else { throw FolderFailure.sourceChanged }
        } else {
            guard !manager.fileExists(atPath: partial.path) else { throw FolderFailure.conflict }
            try manager.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            try protectedWrite(JSONEncoder().encode(journal), to: journalURL)
        }
        if !manager.fileExists(atPath: partial.path) {
            guard journal.committedBytes == 0,
                  manager.createFile(atPath: partial.path, contents: nil) else { throw FolderFailure.resumeUnavailable }
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forUpdating: partial)
        defer { try? input.close(); try? output.close() }
        let partialSize = try output.seekToEnd()
        guard partialSize >= journal.committedBytes else { throw FolderFailure.resumeUnavailable }
        // Reconcile the last durable prefix against source bytes, rather than trusting
        // a byte counter or serializing opaque CryptoKit implementation state.
        try output.seek(toOffset: 0)
        progress(operationId, bytes: journal.committedBytes, total: total, phase: "verifying", confirmed: journal.committedBytes)
        var prefix: UInt64 = 0
        while prefix < journal.committedBytes {
            try control.check()
            let amount = Int(min(1_048_576, journal.committedBytes - prefix))
            let original = try input.read(upToCount: amount) ?? Data()
            let retained = try output.read(upToCount: amount) ?? Data()
            guard original.count == amount, original == retained else { throw FolderFailure.corrupted }
            prefix += UInt64(amount)
        }
        try output.truncate(atOffset: journal.committedBytes)
        try output.seek(toOffset: journal.committedBytes)
        let resumed = journal.committedBytes
        var written = resumed
        var lastCommit = resumed
        var lastEvent = DispatchTime.now().uptimeNanoseconds
        let started = lastEvent
        progress(operationId, bytes: written, total: total, phase: "copying", confirmed: lastCommit)
        while written < total {
            try control.check()
            let data = try input.read(upToCount: Int(min(1_048_576, total - written))) ?? Data()
            guard !data.isEmpty else { throw FolderFailure.sourceChanged }
            try output.write(contentsOf: data)
            written += UInt64(data.count)
            if written - lastCommit >= 8_388_608 || written == total {
                try output.synchronize()
                journal.committedBytes = written
                try protectedWrite(JSONEncoder().encode(journal), to: journalURL)
                lastCommit = written
            }
            if let limit = bytesPerSecond {
                let required = Double(written - resumed) / Double(limit)
                while Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000 < required {
                    try control.check()
                    let remaining = required - Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                    Thread.sleep(forTimeInterval: min(0.1, max(0, remaining)))
                }
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now - lastEvent >= 100_000_000 || written == total {
                progress(operationId, bytes: written, total: total, phase: "copying", confirmed: lastCommit)
                lastEvent = now
            }
        }
        try output.synchronize()
        try output.close()
        progress(operationId, bytes: written, total: total, phase: "verifying", confirmed: written)
        let after = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard after.fileSize == sourceValues.fileSize,
              after.contentModificationDate == sourceValues.contentModificationDate else { throw FolderFailure.sourceChanged }
        guard try hash(partial, control: control) == expected else { throw FolderFailure.corrupted }
        try control.check()
        guard !manager.fileExists(atPath: destination.path) else { throw FolderFailure.conflict }
        // Same-directory rename publishes a complete normal file without exposing partial content.
        try manager.moveItem(at: partial, to: destination)
        do { try manager.removeItem(at: journalURL) }
        catch { event(["type": "folderMaintenance", "operationId": operationId,
                       "message": "The copy was verified. Temporary transfer metadata will be checked again later."]) }
        progress(operationId, bytes: written, total: total, phase: "completed", confirmed: written)
        return result(key: key, bytes: written, hash: expected, resumed: resumed, reused: false)
    }

    private func result(key: String, bytes: UInt64, hash: String, resumed: UInt64, reused: Bool) -> [String: Any] {
        ["key": key, "bytes": bytes, "sha256": hash, "resumedFromBytes": resumed,
         "reused": reused, "integrity": "sha256", "confirmation": "coordinatedDestination"]
    }

    private func progress(_ id: String, bytes: UInt64, total: UInt64, phase: String, confirmed: UInt64) {
        event(["type": "folderProgress", "operationId": id, "bytes": bytes,
               "totalBytes": total, "confirmedBytes": confirmed, "phase": phase])
    }

    private func hash(_ file: URL, control: CopyControl?) throws -> String {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FolderFailure.invalidKey }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hasher = SHA256()
        while true {
            try control?.check()
            let data = try input.read(upToCount: 1_048_576) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func withScope<T>(_ id: String, operation: (URL) throws -> T) throws -> T {
        guard UUID(uuidString: id) != nil else { throw FolderFailure.invalidBookmark }
        let file = stateRoot.appendingPathComponent(id + ".bookmark")
        let bookmark = try Data(contentsOf: file)
        var stale = false
        let root = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil,
                           bookmarkDataIsStale: &stale)
        let scoped = root.startAccessingSecurityScopedResource()
        guard scoped || isAppOwned(root) else { throw FolderFailure.permission }
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw FolderFailure.invalidBookmark }
        if stale {
            let updated = try root.bookmarkData(options: .minimalBookmark,
                includingResourceValuesForKeys: nil, relativeTo: nil)
            try protectedWrite(updated, to: file)
        }
        return try operation(root)
    }

    private func remoteURL(root: URL, key: String, allowRoot: Bool = false,
                           createParents: Bool = false) throws -> URL {
        if allowRoot && key.isEmpty { return root }
        let components = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, key.utf8.count <= 2048,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 240
                  && !$0.contains("\\") && !$0.contains(":") && !$0.contains(".media-workspace-")
                  && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else {
            throw FolderFailure.invalidKey
        }
        var result = root
        for (index, component) in components.enumerated() {
            result.appendPathComponent(String(component))
            if manager.fileExists(atPath: result.path) {
                let values = try result.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true,
                      index == components.count - 1 || values.isDirectory == true else { throw FolderFailure.invalidKey }
            } else if createParents && index < components.count - 1 {
                try manager.createDirectory(at: result, withIntermediateDirectories: false)
            }
        }
        let resolvedRoot = root.resolvingSymlinksInPath().path
        guard result.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/") else { throw FolderFailure.invalidKey }
        return result
    }

    private func localURL(path: String, mustExist: Bool) throws -> URL {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw FolderFailure.invalidKey }
        let file = URL(fileURLWithPath: path)
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first?.resolvingSymlinksInPath().path }
        guard let root = roots.first(where: { file.resolvingSymlinksInPath().path.hasPrefix($0 + "/") }) else {
            throw FolderFailure.invalidKey
        }
        var cursor = file
        while cursor.path != "/" {
            if manager.fileExists(atPath: cursor.path) {
                guard try cursor.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw FolderFailure.invalidKey }
            }
            if cursor.resolvingSymlinksInPath().path == root { break }
            cursor.deleteLastPathComponent()
        }
        if mustExist {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw FolderFailure.missing }
        }
        return file
    }

    private func isAppOwned(_ url: URL) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let path = url.resolvingSymlinksInPath().path
        return path == home || path.hasPrefix(home + "/")
    }

    private func coordinatedRead<T>(_ url: URL, operation: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [],
            error: &coordinationError) { actual in result = Result { try operation(actual) } }
        if let coordinationError { throw coordinationError }
        guard let result else { throw FolderFailure.permission }
        return try result.get()
    }

    private func register(_ id: String, control: CopyControl) throws {
        lock.lock(); defer { lock.unlock() }
        guard operations[id] == nil else { throw FolderFailure.operationActive }
        operations[id] = control
    }

    private func unregister(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        operations.removeValue(forKey: id)
    }

    private func protectedWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    }

    private func perform<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { continuation.resume(with: Result { try operation() }) }
        }
    }

    private struct Journal: Codable {
        let schemaVersion: Int
        let operationId: String
        let bookmarkId: String
        let key: String
        let upload: Bool
        let expectedSha256: String
        let sourceBytes: UInt64
        let sourceModified: Double?
        var committedBytes: UInt64
        func sameSource(as other: Journal) -> Bool {
            schemaVersion == 1 && operationId == other.operationId && bookmarkId == other.bookmarkId
                && key == other.key && upload == other.upload && expectedSha256 == other.expectedSha256
                && sourceBytes == other.sourceBytes && sourceModified == other.sourceModified
        }
    }

    private final class CopyControl {
        private let lock = NSLock()
        private var cancelled = false
        private var coordinator: NSFileCoordinator?
        func setCoordinator(_ value: NSFileCoordinator) {
            lock.lock(); coordinator = value; let shouldCancel = cancelled; lock.unlock()
            if shouldCancel { value.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true; let active = coordinator; lock.unlock()
            active?.cancel()
        }
        func check() throws {
            lock.lock(); let value = cancelled; lock.unlock()
            if value { throw FolderFailure.cancelled }
        }
    }
}

private enum FolderFailure: LocalizedError {
    case permission, invalidBookmark, invalidKey, metadataTooLarge, operationActive
    case missing, conflict, sourceChanged, corrupted, resumeUnavailable, cancelled
    var errorDescription: String? {
        switch self {
        case .permission: return "This folder is unavailable. Unlock your iPad and choose the folder again in Files."
        case .invalidBookmark: return "Choose your shared folder again in Files."
        case .invalidKey: return "This file has an unsafe or unsupported name."
        case .metadataTooLarge: return "The shared recording metadata is too large to read safely."
        case .operationActive: return "This transfer is already running."
        case .missing: return "This file is no longer available."
        case .conflict: return "A different file already uses this name. Choose another name; your existing files were kept."
        case .sourceChanged: return "The source file changed. Start a new transfer from the completed file."
        case .corrupted: return "This copy did not pass its integrity check. Your original file was kept."
        case .resumeUnavailable: return "The saved transfer position is unavailable. Start this transfer again."
        case .cancelled: return "Transfer paused. Reopen the app to resume sharing."
        }
    }
}
