import Foundation
import CryptoKit
import Darwin

/// App-private ownership index and OS leases for per-recording export checkpoints.
/// Completed user exports are receipts, never cleanup candidates.
final class NativeExportRecovery {
    fileprivate static let owner = "studio-native-media-export"
    fileprivate static let marker = ".studio-export-owner.json"
    let exportRoot: URL
    let registry: URL
    init(exportRoot: URL) throws {
        self.exportRoot = exportRoot.standardizedFileURL.resolvingSymlinksInPath()
        registry = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EditingRecovery", isDirectory: true)
        if FileManager.default.fileExists(atPath: registry.path),
           try registry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw NativeRecoveryFailure("The editing recovery folder is linked. Your recordings are safe.")
        }
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    }
    fileprivate func recordURL(_ id: String) throws -> URL {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw NativeRecoveryFailure("The recovery identifier is invalid.") }
        return registry.appendingPathComponent(id + ".json")
    }
    fileprivate func acquire(_ id: String) throws -> Int32 {
        let path = try recordURL(id).appendingPathExtension("lock")
        if FileManager.default.fileExists(atPath: path.path),
           try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw NativeRecoveryFailure("The export recovery lock is unsafe.")
        }
        let descriptor = Darwin.open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw NativeRecoveryFailure("Export recovery storage is unavailable.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); throw NativeRecoveryFailure("This export is already active in another application window.")
        }
        return descriptor
    }
    fileprivate func read(_ id: String) throws -> [String: Any]? {
        let url = try recordURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let value = try readJSON(url, limit: 16 * 1024 * 1024)
        guard value["owner"] as? String == Self.owner, value["schemaVersion"] as? Int == 1,
              value["exportId"] as? String == id, let targetPath = value["target"] as? String,
              let stagePath = value["stage"] as? String, let nonce = value["nonce"] as? String,
              nonce.count == 64, nonce.allSatisfy({ $0.isHexDigit }),
              let input = value["inputs"] as? [[String: Any]], !input.isEmpty, input.count <= 131072,
              let updated = value["updatedUtc"] as? String, date(updated) != nil,
              let state = value["state"] as? String, ["preparing", "interrupted", "ready", "published"].contains(state),
              let ids = value["recordingIds"] as? [String], !ids.isEmpty, ids.count <= 32,
              Set(ids).count == ids.count, ids.allSatisfy({ UUID(uuidString: $0) != nil }),
              let expected = value["expectedFiles"] as? [String], !expected.isEmpty,
              Set(expected).count == expected.count,
              expected.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 && $0 == URL(fileURLWithPath: $0).lastPathComponent }),
              input.allSatisfy({ ($0["path"] as? String)?.hasPrefix("/") == true &&
                  ($0["sha256"] as? String)?.count == 64 &&
                  ($0["sha256"] as? String)?.allSatisfy({ $0.isHexDigit }) == true }),
              value["checkpoints"] is [String: [String: Any]] else { throw NativeRecoveryFailure("The export journal failed its ownership check.") }
        let target = URL(fileURLWithPath: targetPath).standardizedFileURL
        let stage = URL(fileURLWithPath: stagePath).standardizedFileURL
        guard target.path == targetPath, stage.path == stagePath,
              target.path.hasPrefix(exportRoot.path + "/"), stage.path.hasPrefix(exportRoot.path + "/"),
              target.deletingLastPathComponent() == stage.deletingLastPathComponent(),
              stage.lastPathComponent.range(of: "^\\.editing-export-[a-f0-9]{32}$", options: .regularExpression) != nil else {
            throw NativeRecoveryFailure("The export recovery paths are unsafe.")
        }
        return value
    }
    func open(exportId: String, target: URL, fingerprint: String,
        inputs: [[String: Any]], recordingIds: [String], expectedFiles: [String],
        check: @escaping () throws -> Void) throws -> NativeExportCheckpoint {
        let descriptor = try acquire(exportId)
        do {
            var data = try read(exportId)
            if let saved = data {
                guard saved["fingerprint"] as? String == fingerprint,
                      saved["target"] as? String == target.path else {
                    throw NativeRecoveryFailure("This recovery request no longer matches its original footage or timing. Start a new export.")
                }
            } else {
                guard !FileManager.default.fileExists(atPath: target.path) else {
                    throw NativeRecoveryFailure("Choose a new export folder. Existing files were preserved.")
                }
                let nonce = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
                let stage = target.deletingLastPathComponent().appendingPathComponent(".editing-export-\(nonce.prefix(32))", isDirectory: true)
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
                data = ["owner": Self.owner, "schemaVersion": 1, "exportId": exportId, "nonce": nonce,
                    "target": target.path, "stage": stage.path, "fingerprint": fingerprint, "inputs": inputs,
                    "recordingIds": recordingIds, "expectedFiles": expectedFiles,
                    "checkpoints": [String: [String: Any]](), "state": "preparing", "updatedUtc": timestamp(Date())]
                try writeJSON(["owner": Self.owner, "schemaVersion": 1, "exportId": exportId, "nonce": nonce],
                    stage.appendingPathComponent(Self.marker))
                try writeJSON(data!, try recordURL(exportId))
            }
            let checkpoint = NativeExportCheckpoint(manager: self, id: exportId, data: data!, descriptor: descriptor, check: check)
            try checkpoint.verifyOwner()
            if FileManager.default.fileExists(atPath: target.path) {
                guard checkpoint.targetIsOwned() else { throw NativeRecoveryFailure("The destination belongs to another export. Its files and checkpoints were preserved.") }
                try checkpoint.verifyPublished()
            }
            else { try checkpoint.resetUnfinished() }
            return checkpoint
        } catch { flock(descriptor, LOCK_UN); Darwin.close(descriptor); throw error }
    }
    func report(staleAfterSeconds: Double = 604800, check: @escaping () throws -> Void = {}) throws -> [String: Any] {
        guard staleAfterSeconds.isFinite, staleAfterSeconds >= 0 else { throw NativeRecoveryFailure("Choose a valid recovery cleanup age.") }
        var pending: [[String: Any]] = [], published: [[String: Any]] = [], cleaned: [String] = [], issues: [String] = []
        let entries = try FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)
        for file in entries where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            var descriptor: Int32 = -1
            do {
                try check()
                descriptor = try acquire(id)
                defer { flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1 }
                guard let data = try read(id) else { continue }
                let checkpoint = NativeExportCheckpoint(manager: self, id: id, data: data, descriptor: -1, check: check)
                try checkpoint.verifyOwner()
                if !checkpoint.published, checkpoint.targetIsOwned() { try checkpoint.verifyPublished() }
                if checkpoint.published { _ = try checkpoint.manifest() }
                if !checkpoint.published, let text = checkpoint.data["updatedUtc"] as? String,
                   let updated = date(text), Date().timeIntervalSince(updated) >= staleAfterSeconds {
                    try checkpoint.requireOriginals(); try checkpoint.deleteStage()
                    try FileManager.default.removeItem(at: recordURL(id)); cleaned.append(id)
                } else if checkpoint.published { published.append(checkpoint.info) }
                else { pending.append(checkpoint.info) }
            } catch { try check(); issues.append("Export \(id): \(error.localizedDescription)") }
        }
        return ["pending": pending, "published": published, "cleanedExportIds": cleaned, "issues": issues]
    }
    func discard(_ id: String, check: @escaping () throws -> Void = {}) throws {
        let descriptor = try acquire(id)
        defer { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
        guard let data = try read(id) else { return }
        let checkpoint = NativeExportCheckpoint(manager: self, id: id, data: data, descriptor: -1, check: check)
        try checkpoint.verifyOwner()
        guard !checkpoint.published, !checkpoint.targetIsOwned() else {
            throw NativeRecoveryFailure("Completed editing exports are never removed by recovery cleanup.")
        }
        try checkpoint.requireOriginals(); try checkpoint.deleteStage(); try FileManager.default.removeItem(at: recordURL(id))
    }
}

final class NativeExportCheckpoint {
    fileprivate let manager: NativeExportRecovery
    let id: String
    fileprivate var data: [String: Any]
    private var descriptor: Int32
    private let check: () throws -> Void
    init(manager: NativeExportRecovery, id: String, data: [String: Any], descriptor: Int32, check: @escaping () throws -> Void) {
        self.manager = manager; self.id = id; self.data = data; self.descriptor = descriptor; self.check = check
    }
    var stage: URL { URL(fileURLWithPath: data["stage"] as! String, isDirectory: true) }
    var target: URL { URL(fileURLWithPath: data["target"] as! String, isDirectory: true) }
    var published: Bool { data["state"] as? String == "published" }
    private var checkpoints: [String: [String: Any]] { data["checkpoints"] as? [String: [String: Any]] ?? [:] }
    var info: [String: Any] { ["exportId": id, "destinationDirectory": target.path,
        "recordingIds": data["recordingIds"] as! [String], "completedRecordings": checkpoints.count,
        "totalRecordings": (data["recordingIds"] as! [String]).count,
        "updatedUtc": data["updatedUtc"] as! String, "published": published] }
    func close() { if descriptor >= 0 { flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1 } }
    deinit { close() }
    private func persist() throws { data["updatedUtc"] = timestamp(Date()); try writeJSON(data, manager.recordURL(id)) }
    func verifyOwner() throws {
        let root = FileManager.default.fileExists(atPath: stage.path) ? stage : target
        try noLinks(root, within: manager.exportRoot)
        let owner = try readJSON(root.appendingPathComponent(NativeExportRecovery.marker), limit: 4096)
        guard owner["owner"] as? String == NativeExportRecovery.owner, owner["exportId"] as? String == id,
              owner["nonce"] as? String == data["nonce"] as? String else { throw NativeRecoveryFailure("The export folder belongs to another operation.") }
    }
    func targetIsOwned() -> Bool {
        do {
            try noLinks(target, within: manager.exportRoot)
            let owner = try readJSON(target.appendingPathComponent(NativeExportRecovery.marker), limit: 4096)
            return owner["owner"] as? String == NativeExportRecovery.owner && owner["exportId"] as? String == id && owner["nonce"] as? String == data["nonce"] as? String
        } catch { return false }
    }
    func requireOriginals() throws {
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }
        var checked = Set<String>()
        for input in data["inputs"] as! [[String: Any]] {
            guard let path = input["path"] as? String, let digest = input["sha256"] as? String,
                  !path.hasPrefix(stage.path + "/") else { throw NativeRecoveryFailure("The original footage reference is unsafe.") }
            let source = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
            if !checked.insert(source.path + "\0" + digest).inserted { continue }
            let before = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let actual = try recoveryHash(source, check: check)
            _ = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
            let after = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard actual == digest, before.fileSize == after.fileSize,
                  before.contentModificationDate == after.contentModificationDate else {
                throw NativeRecoveryFailure("Original footage changed. Recovery files were retained for safety.")
            }
        }
    }
    private func valid(_ checkpoint: [String: Any], root: URL, index: Int?) throws -> Bool {
        let ids = data["recordingIds"] as! [String]
        guard let index, ids.indices.contains(index) else { return false }
        guard let entry = checkpoint["entry"] as? [String: Any], let record = entry["id"] as? String,
              record == ids[index], let video = entry["videoFile"] as? String,
              let audio = entry["audioTracks"] as? [[String: Any]],
              let files = checkpoint["files"] as? [[String: Any]], !files.isEmpty else { return false }
        guard audio.allSatisfy({ $0["file"] is String }) else { return false }
        let names = [video] + audio.map { $0["file"] as! String }
        guard Set(names).count == names.count, files.count == names.count else { return false }
        let expected = data["expectedFiles"] as! [String]
        var inventory = Set<String>()
        for file in files {
            try check()
            guard let name = file["name"] as? String, name == URL(fileURLWithPath: name).lastPathComponent,
                  inventory.insert(name).inserted, names.contains(name), expected.contains(name),
                  let expectedHash = file["sha256"] as? String, expectedHash.count == 64,
                  expectedHash.allSatisfy({ $0.isHexDigit }),
                  let bytes = file["bytes"] as? NSNumber, bytes.int64Value > 0,
                  bytes.doubleValue == Double(bytes.int64Value) else { return false }
            let url = root.appendingPathComponent(name)
            do {
                try noLinks(url, within: root)
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, values.fileSize == bytes.intValue,
                      try recoveryHash(url, check: check) == expectedHash else { return false }
            } catch { try check(); return false }
        }
        return true
    }
    func checkpoint(_ index: Int) throws -> [String: Any]? {
        guard let saved = checkpoints[String(index)], try valid(saved, root: stage, index: index) else { return nil }
        return saved["entry"] as? [String: Any]
    }
    func save(_ index: Int, entry: [String: Any]) throws {
        let audio = entry["audioTracks"] as? [[String: Any]] ?? []
        let names = [entry["videoFile"] as! String] + audio.map { $0["file"] as! String }
        var files: [[String: Any]] = []
        for name in names {
            guard name == URL(fileURLWithPath: name).lastPathComponent,
                  (data["expectedFiles"] as! [String]).contains(name) else { throw NativeRecoveryFailure("An editing output name is unsafe.") }
            let url = stage.appendingPathComponent(name); try noLinks(url, within: stage)
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            files.append(["name": name, "bytes": size, "sha256": try recoveryHash(url, check: check)])
        }
        var all = checkpoints; all[String(index)] = ["entry": entry, "files": files]; data["checkpoints"] = all; try persist()
    }
    func resetUnfinished() throws {
        var all = checkpoints
        for (key, checkpoint) in all { if try !valid(checkpoint, root: stage, index: Int(key)) { all.removeValue(forKey: key) } }
        let children = try ownedChildren()
        let keep = Set([NativeExportRecovery.marker] + all.values.flatMap { ($0["files"] as! [[String: Any]]).map { $0["name"] as! String } })
        for url in children where !keep.contains(url.lastPathComponent) { try FileManager.default.removeItem(at: url) }
        data["checkpoints"] = all; data["state"] = "preparing"; try persist()
    }
    private func ownedChildren() throws -> [URL] {
        try verifyOwner()
        let expected = Set(data["expectedFiles"] as! [String]).union([NativeExportRecovery.marker, "Recording Manifest.json"])
        let children = try FileManager.default.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil)
        for url in children {
            try check()
            try noLinks(url, within: stage)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true,
                  expected.contains(url.lastPathComponent) ||
                    url.lastPathComponent.range(of: "^\\.rendered-[0-9]+\\.mp4$|^\\.encoded-audio-[0-9]+-[0-9]+\\.m4a$", options: .regularExpression) != nil else {
                throw NativeRecoveryFailure("Recovery found an unowned file. The export folder was retained.")
            }
        }
        return children
    }
    func deleteStage() throws {
        let children = try ownedChildren()
        try check()
        for url in children { try check(); try FileManager.default.removeItem(at: url) }
        try FileManager.default.removeItem(at: stage)
    }
    func mark(_ state: String) throws { data["state"] = state; try persist() }
    func verifyPublished() throws {
        guard checkpoints.count == (data["recordingIds"] as! [String]).count else { throw NativeRecoveryFailure("An existing export is incomplete and was preserved.") }
        for (key, checkpoint) in checkpoints { guard try valid(checkpoint, root: target, index: Int(key)) else { throw NativeRecoveryFailure("Completed export files changed and were preserved.") } }
        _ = try manifest(); try mark("published")
    }
    func manifest() throws -> [String: Any] {
        let value = try readJSON(target.appendingPathComponent("Recording Manifest.json"), limit: 16 * 1024 * 1024)
        guard value["schemaVersion"] as? Int == 1, let entries = value["recordings"] as? [[String: Any]],
              entries.count == (data["recordingIds"] as! [String]).count else { throw NativeRecoveryFailure("The completed export manifest changed.") }
        let expected = data["expectedFiles"] as! [String]
        var ids = Set<String>()
        for entry in entries {
            guard let record = entry["id"] as? String, ids.insert(record).inserted,
                  (data["recordingIds"] as! [String]).contains(record), let video = entry["videoFile"] as? String else { throw NativeRecoveryFailure("The completed manifest contains conflicting recordings.") }
            guard let index = (data["recordingIds"] as! [String]).firstIndex(of: record),
                  let saved = checkpoints[String(index)]?["entry"] as? [String: Any],
                  NSDictionary(dictionary: entry).isEqual(to: saved) else {
                throw NativeRecoveryFailure("The completed manifest no longer matches its validated media.")
            }
            guard let audio = entry["audioTracks"] as? [[String: Any]],
                  audio.allSatisfy({ $0["file"] is String }) else { throw NativeRecoveryFailure("The completed manifest has invalid audio tracks.") }
            let names = [video] + audio.map { $0["file"] as! String }
            guard Set(names).count == names.count, names.allSatisfy({ $0 == URL(fileURLWithPath: $0).lastPathComponent && expected.contains($0) }) else { throw NativeRecoveryFailure("The completed manifest contains an unsafe path.") }
        }
        return value
    }
}

func nativeExportFingerprint(_ value: [String: Any]) throws -> String {
    let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}
private func readJSON(_ url: URL, limit: Int) throws -> [String: Any] {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
          let bytes = values.fileSize, bytes <= limit,
          let result = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { throw NativeRecoveryFailure("An export recovery file is unsafe or invalid.") }
    return result
}
private func writeJSON(_ value: [String: Any], _ url: URL) throws {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: url, options: .atomic)
    let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }; try handle.synchronize()
}
private func noLinks(_ candidate: URL, within root: URL) throws {
    let root = root.standardizedFileURL.resolvingSymlinksInPath()
    guard candidate.standardizedFileURL.path.hasPrefix(root.path + "/") || candidate.standardizedFileURL.path == root.path else { throw NativeRecoveryFailure("A recovery path escaped the export folder.") }
    var cursor = candidate
    while cursor.standardizedFileURL.path != root.path {
        let values = try cursor.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw NativeRecoveryFailure("Linked recovery files were retained without cleanup.") }
        cursor.deleteLastPathComponent()
    }
}
private func recoveryHash(_ url: URL, check: () throws -> Void) throws -> String {
    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }; var digest = SHA256()
    while true { try check(); let block = try file.read(upToCount: 1024 * 1024) ?? Data(); if block.isEmpty { break }; digest.update(data: block) }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
}
private func timestamp(_ value: Date) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; return f.string(from: value) }
private func date(_ value: String) -> Date? {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
    if let result = f.date(from: value) { return result }; f.formatOptions = [.withInternetDateTime]; return f.date(from: value)
}
private struct NativeRecoveryFailure: LocalizedError { let message: String; init(_ value: String) { message = value }; var errorDescription: String? { message } }
