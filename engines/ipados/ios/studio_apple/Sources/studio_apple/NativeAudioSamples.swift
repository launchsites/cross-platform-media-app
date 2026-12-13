import AVFoundation
import Foundation

/// Decodes a bounded analysis window only. Missing audio is an error; no dummy
/// samples or inferred waveform alignment results are manufactured here.
enum NativeAudioSamples {
    private static let worker = DispatchQueue(label: "media.workspace.audio-analysis", qos: .utility)
    struct Window {
        let pcm: Data
        let sampleRate: Int
        let actualStartSeconds: Double
    }

    static func load(path: String, startSeconds: Double, durationSeconds: Double,
                     sampleRate: Int = 8000, audioTrackIndex: Int = 0) async throws -> Window {
        guard startSeconds.isFinite, startSeconds >= 0,
              durationSeconds.isFinite, durationSeconds > 0, durationSeconds <= 60,
              sampleRate == 8000, audioTrackIndex >= 0 else {
            throw CaptureFailure.unavailable("Choose an audio window of up to one minute.")
        }
        let manager = FileManager.default
        let roots = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory]
            .compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        let file = try SandboxMediaValidator.safeURL(path: path, allowedRoots: roots)
        let asset = try LocalMP4Asset.open(file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(audioTrackIndex) else {
            throw CaptureFailure.unavailable("This video does not contain the selected audio track. Use a manual timing adjustment.")
        }
        let duration = try await asset.load(.duration)
        guard duration.isNumeric, duration.seconds.isFinite, startSeconds < duration.seconds else {
            throw CaptureFailure.unavailable("There is no audio at the selected position.")
        }
        let seconds = min(durationSeconds, duration.seconds - startSeconds)
        let selected = tracks[audioTrackIndex]
        return try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do {
                    let result = try read(asset: asset, track: selected, startSeconds: startSeconds,
                        durationSeconds: seconds, sampleRate: sampleRate)
                    continuation.resume(returning: result)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func read(asset: AVAsset, track: AVAssetTrack, startSeconds: Double,
                             durationSeconds: Double, sampleRate: Int) throws -> Window {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw CaptureFailure.unavailable("This audio track cannot be read for timing analysis.")
        }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: startSeconds, preferredTimescale: 60_000),
            duration: CMTime(seconds: durationSeconds, preferredTimescale: 60_000))
        guard reader.startReading() else {
            throw CaptureFailure.unavailable("The selected audio could not be decoded.")
        }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let maximumFrames = min(480_000, Int((durationSeconds * Double(sampleRate)).rounded(.up)))
        var data = Data()
        data.reserveCapacity(maximumFrames * MemoryLayout<Float>.size)
        var firstPTS: Double?
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isNumeric, pts.seconds.isFinite,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  format.pointee.mFormatID == kAudioFormatLinearPCM,
                  format.pointee.mChannelsPerFrame == 1, format.pointee.mBitsPerChannel == 32,
                  format.pointee.mSampleRate == Double(sampleRate),
                  format.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  let block = CMSampleBufferGetDataBuffer(sample) else {
                throw CaptureFailure.unavailable("The decoded audio format is unsuitable for timing analysis.")
            }
            let currentFrames = data.count / MemoryLayout<Float>.size
            if firstPTS == nil { firstPTS = pts.seconds }
            let expectedPTS = (firstPTS ?? pts.seconds) + Double(currentFrames) / Double(sampleRate)
            guard abs(pts.seconds - expectedPTS) <= 0.010 else {
                throw CaptureFailure.unavailable("This audio contains timing gaps. Use a manual timing adjustment.")
            }
            let frames = min(CMSampleBufferGetNumSamples(sample), maximumFrames - currentFrames)
            if frames <= 0 { break }
            let byteCount = frames * MemoryLayout<Float>.size
            guard CMBlockBufferGetDataLength(block) >= byteCount else {
                throw CaptureFailure.unavailable("The decoded audio is incomplete.")
            }
            var chunk = Data(count: byteCount)
            let status = chunk.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount,
                    destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else {
                throw CaptureFailure.unavailable("The decoded audio samples could not be read.")
            }
            data.append(chunk)
            if data.count / MemoryLayout<Float>.size >= maximumFrames { break }
        }
        guard reader.status != .failed, !data.isEmpty, let actualStart = firstPTS else {
            throw CaptureFailure.unavailable("This part of the video has no usable audio. Use a manual timing adjustment.")
        }
        let valid = data.withUnsafeBytes { bytes -> Bool in
            for index in stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.size) {
                if !bytes.loadUnaligned(fromByteOffset: index, as: Float.self).isFinite { return false }
            }
            return true
        }
        guard valid else { throw CaptureFailure.unavailable("This audio contains invalid samples.") }
        return Window(pcm: data, sampleRate: sampleRate, actualStartSeconds: actualStart)
    }
}
