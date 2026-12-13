import AVFoundation
import Foundation

/// Actual captured PCM levels. Invoke process/reset on the capture queue only.
/// Every received sample contributes to the window; only delivery is throttled.
/// A missing result means no new valid measurement, never fabricated silence.
final class NativeAudioMeter {
    private static let maximumFrames = 8_192
    private static let maximumChannels = 8
    private static let windowNanoseconds: UInt64 = 200_000_000
    private let onUnavailable: (String) -> Void
    private let clock: () -> UInt64
    private var signature: FormatSignature?
    private var buffer: AVAudioPCMBuffer?
    private var warnedForFormat = false
    private var windowStart: UInt64?
    private var squaredSum: Double = 0
    private var sampleCount: UInt64 = 0
    private var windowPeak: Double = 0

    init(onUnavailable: @escaping (String) -> Void = { _ in },
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.onUnavailable = onUnavailable
        self.clock = clock
    }

    func reset() {
        signature = nil
        buffer = nil
        warnedForFormat = false
        clearWindow()
    }

    func process(_ sample: CMSampleBuffer) -> (rms: Double, peak: Double)? {
        guard CMSampleBufferDataIsReady(sample) else { return nil }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            observe(nil)
            unavailable("Audio activity is unavailable for this capture format. Recording continues.")
            return nil
        }
        let basic = stream.pointee
        let current = FormatSignature(basic)
        observe(current)
        let frames = CMSampleBufferGetNumSamples(sample)
        let floating = basic.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let signed = basic.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let planar = basic.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(basic.mChannelsPerFrame)
        let bytes = Int(basic.mBitsPerChannel / 8)
        let validKind = floating ? [32, 64].contains(basic.mBitsPerChannel)
                                : signed && [16, 32].contains(basic.mBitsPerChannel)
        guard basic.mFormatID == kAudioFormatLinearPCM, validKind,
              basic.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              basic.mFormatFlags & kAudioFormatFlagIsPacked != 0,
              basic.mFormatFlags & kAudioFormatFlagIsAlignedHigh == 0,
              channels > 0, channels <= Self.maximumChannels,
              basic.mSampleRate.isFinite, basic.mSampleRate > 0,
              basic.mFramesPerPacket == 1,
              basic.mBytesPerFrame == UInt32(bytes * (planar ? 1 : channels)),
              frames > 0, frames <= Self.maximumFrames else {
            unavailable("Audio activity is unavailable for this capture format. Recording continues.")
            return nil
        }
        if buffer == nil {
            guard let format = AVAudioFormat(streamDescription: stream),
                  let prepared = AVAudioPCMBuffer(pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(Self.maximumFrames)) else {
                unavailable("Audio activity could not allocate its measurement buffer. Recording continues.")
                return nil
            }
            buffer = prepared
        }
        guard let buffer else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard validBuffers(buffer.mutableAudioBufferList, frames: frames,
                           channels: channels, bytes: bytes, planar: planar) else {
            unavailable("Audio activity received an invalid audio buffer. Recording continues.")
            return nil
        }
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        guard status == noErr,
              validBuffers(buffer.mutableAudioBufferList, frames: frames,
                           channels: channels, bytes: bytes, planar: planar) else {
            unavailable("Audio activity could not read the captured audio. Recording continues.")
            return nil
        }
        var energy: Double = 0
        var peak: Double = 0
        var count: UInt64 = 0
        for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audio.mData else { return nil }
            let values = frames * Int(audio.mNumberChannels)
            for index in 0..<values {
                let value: Double
                if floating && bytes == 4 {
                    value = Double(data.assumingMemoryBound(to: Float.self)[index])
                } else if floating {
                    value = data.assumingMemoryBound(to: Double.self)[index]
                } else if bytes == 2 {
                    value = Double(data.assumingMemoryBound(to: Int16.self)[index]) / 32_768
                } else {
                    value = Double(data.assumingMemoryBound(to: Int32.self)[index]) / 2_147_483_648
                }
                guard value.isFinite else {
                    unavailable("Audio activity received invalid audio samples. Recording continues.")
                    return nil
                }
                energy += value * value
                peak = max(peak, abs(value))
                count += 1
            }
        }
        guard energy.isFinite, (squaredSum + energy).isFinite,
              count > 0, sampleCount <= UInt64.max - count else {
            unavailable("Audio activity received invalid audio levels. Recording continues.")
            return nil
        }
        squaredSum += energy
        sampleCount += count
        windowPeak = max(windowPeak, peak)
        let now = clock()
        guard let start = windowStart else { windowStart = now; return nil }
        guard now >= start, now - start >= Self.windowNanoseconds else { return nil }
        let rms = sqrt(squaredSum / Double(sampleCount))
        let measuredPeak = windowPeak
        // Preserve actual over-full-scale floating point levels for clipping warnings.
        // The UI may clamp drawing, but should not replace these measured values.
        squaredSum = 0
        sampleCount = 0
        windowPeak = 0
        windowStart = now
        return (rms, measuredPeak)
    }

    private func validBuffers(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int,
                              channels: Int, bytes: Int, planar: Bool) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard buffers.count == (planar ? channels : 1) else { return false }
        for audio in buffers {
            let expectedChannels = planar ? 1 : channels
            let required = frames * expectedChannels * bytes
            guard Int(audio.mNumberChannels) == expectedChannels,
                  Int(audio.mDataByteSize) >= required,
                  let data = audio.mData,
                  UInt(bitPattern: data) % UInt(bytes) == 0 else { return false }
        }
        return true
    }

    private func observe(_ value: FormatSignature?) {
        if signature != value {
            signature = value
            buffer = nil
            warnedForFormat = false
            clearWindow()
        }
    }

    private func unavailable(_ message: String) {
        clearWindow()
        guard !warnedForFormat else { return }
        warnedForFormat = true
        onUnavailable(message)
    }

    private func clearWindow() {
        squaredSum = 0
        sampleCount = 0
        windowPeak = 0
        windowStart = nil
    }

    private struct FormatSignature: Equatable {
        let sampleRate: Double
        let formatID: UInt32
        let flags: UInt32
        let bytesPerPacket: UInt32
        let framesPerPacket: UInt32
        let bytesPerFrame: UInt32
        let channels: UInt32
        let bits: UInt32
        init(_ basic: AudioStreamBasicDescription) {
            sampleRate = basic.mSampleRate.isFinite ? basic.mSampleRate : -1
            formatID = basic.mFormatID
            flags = basic.mFormatFlags
            bytesPerPacket = basic.mBytesPerPacket
            framesPerPacket = basic.mFramesPerPacket
            bytesPerFrame = basic.mBytesPerFrame
            channels = basic.mChannelsPerFrame
            bits = basic.mBitsPerChannel
        }
    }
}
