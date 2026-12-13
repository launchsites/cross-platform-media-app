import AVFoundation
import Foundation

/// Every native local-video reader uses this factory. A file extension is never
/// treated as a container proof, and the framework may not resolve external data.
enum LocalMP4Asset {
    static var options: [String: Any] {
        [AVURLAssetReferenceRestrictionsKey:
            NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
         AVURLAssetPreferPreciseDurationAndTimingKey: true]
    }

    static func open(_ candidate: URL) throws -> AVURLAsset {
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }
        let file = try SandboxMediaValidator.safeURL(path: candidate.path, allowedRoots: roots)
        try validateContainer(file)
        return AVURLAsset(url: file, options: options)
    }

    /// Bounded top-level ISO-BMFF inspection before AVFoundation sees any bytes.
    /// This rejects HLS playlists/reference MOVs renamed .mp4. It is a container
    /// boundary check, not full codec decoding or a substitute for forbidAll.
    static func validateContainer(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 32 else { throw invalid() }
        var offset: UInt64 = 0
        var boxes = 0
        var movie = false
        var media = false
        while offset < length {
            boxes += 1
            guard boxes <= 10_000, length - offset >= 8 else { throw invalid() }
            try handle.seek(toOffset: offset)
            let header = try handle.read(upToCount: 8) ?? Data()
            guard header.count == 8 else { throw invalid() }
            let typeBytes = header[4..<8]
            guard typeBytes.allSatisfy({ (32...126).contains($0) }),
                  let type = String(data: typeBytes, encoding: .ascii) else { throw invalid() }
            var size = UInt64(uint32(header, 0))
            var headerBytes: UInt64 = 8
            if size == 1 {
                let extended = try handle.read(upToCount: 8) ?? Data()
                guard extended.count == 8 else { throw invalid() }
                size = (UInt64(uint32(extended, 0)) << 32) | UInt64(uint32(extended, 4))
                headerBytes = 16
            } else if size == 0 {
                size = length - offset
            }
            guard size >= headerBytes, size <= length - offset else { throw invalid() }
            if offset == 0 {
                guard type == "ftyp", size >= headerBytes + 8, size <= 4096 else { throw invalid() }
                let brands = try handle.read(upToCount: Int(size - headerBytes)) ?? Data()
                guard brands.count == Int(size - headerBytes),
                      let major = String(data: brands.prefix(4), encoding: .ascii),
                      ["isom", "iso2", "iso3", "iso4", "iso5", "iso6", "iso7", "iso8", "iso9",
                       "mp41", "mp42", "avc1", "dash", "cmfc", "cmfs", "M4V ", "MSNV"].contains(major) else {
                    throw invalid()
                }
            } else if type == "ftyp" {
                throw invalid()
            }
            if type == "moov" { movie = true }
            if type == "mdat", size > headerBytes { media = true }
            offset += size
        }
        guard offset == length, movie, media else { throw invalid() }
    }

    private static func uint32(_ bytes: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { ($0 << 8) | UInt32(bytes[offset + $1]) }
    }
    private static func invalid() -> CaptureFailure {
        .unavailable("This file is not a supported self-contained MP4 video. Your original file was kept.")
    }
}
