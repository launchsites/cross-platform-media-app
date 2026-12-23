import Foundation
import AVFoundation

// Standalone simulator experiment. No bot token, audio input, or Studio data.
@main struct DiscordVoiceProbe {
    static func gateway() async throws {
        let socket = URLSession.shared.webSocketTask(with: URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")!)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        let timeout = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            socket.cancel()
        }
        defer { timeout.cancel() }
        guard case .string(let text) = try await socket.receive(),
              let hello = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String:Any],
              hello["op"] as? Int == 10 else { throw Failure.gateway }
        print("Discord public gateway HELLO received. No identification sent.")
    }

    enum Failure: Error { case gateway, codec, packet }
    static func decode(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard let opus = AVAudioFormat(settings: [
            AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 64000]),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2),
              let decoder = AVAudioConverter(from: opus, to: pcm) else { throw Failure.codec }
        var samples = [Float]()
        guard data.count >= 24160 else { throw Failure.packet }
        for offset in stride(from: 0, to: 24160, by: 160) {
            let packet = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 160)
            data.copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self), from: offset..<offset+160)
            packet.byteLength = 160
            packet.packetCount = 1
            packet.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 960, mDataByteSize: 160)
            let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960)!
            var error: NSError?
            var sent = false
            let status = decoder.convert(to: output, error: &error) { _, state in
                if sent { state.pointee = .noDataNow; return nil }
                sent = true
                state.pointee = .haveData
                return packet
            }
            if let error { throw error }
            guard status != .error, output.frameLength > 0, output.frameLength <= 960 else { print(offset, status.rawValue, output.frameLength, opus); throw Failure.packet }
            samples.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        }
        print("Decoded frames", samples.count)
        guard samples.count >= 144000 else { throw Failure.packet }
        return Array(samples.prefix(144000))
    }

    static func rms(_ samples: [Float]) -> Float {
        sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count))
    }
    // Model one coordinator for a single channel. Test clients share this instance.
    struct Session {
        private(set) var clients = Set<Int>()
        private(set) var present = Set<Int>()
        private(set) var agreed = Set<Int>()
        mutating func roster(_ members: Set<Int>) {
            present = members
            agreed.formIntersection(members)
        }
        mutating func consent(_ member: Int, _ allow: Bool) {
            guard present.contains(member) else { return }
            if allow { agreed.insert(member) } else { agreed.remove(member) }
        }
        mutating func start(_ client: Int) -> Bool {
            let join = clients.isEmpty
            clients.insert(client)
            return join
        }
        mutating func stop(_ client: Int) -> Bool {
            guard clients.remove(client) != nil && clients.isEmpty else { return false }
            agreed.removeAll()
            return true
        }
        func recipients(_ speaker: Int) -> Set<Int> {
            present.contains(speaker) && agreed == present ? clients : []
        }
    }
    static func checkSession() {
        var session = Session()
        precondition(session.start(1))
        precondition(!session.start(1) && !session.start(2))
        session.roster([10, 20])
        session.consent(10, true)
        precondition(session.recipients(10).isEmpty)
        session.consent(20, true)
        precondition(session.recipients(10) == [1, 2] && session.recipients(99).isEmpty)
        session.roster([10, 20, 30])
        precondition(session.recipients(20).isEmpty)
        session.roster([10, 20])
        precondition(!session.stop(1) && session.recipients(20) == [2])
        session.consent(10, false)
        precondition(session.recipients(20).isEmpty)
        precondition(session.stop(2) && session.start(1) && session.agreed.isEmpty)
        print("Single coordinator simulation passed. Duplicate starts, two clients, newcomer, withdrawal, final stop and restart.")
    }
    static func main() async {
        checkSession()
        var failed = false
        do { try await gateway() } catch { print("Gateway unavailable", (error as NSError).code); failed = true }
        do {
            let folder = URL(fileURLWithPath: CommandLine.arguments[1])
            let tracks = try ["1.raw","2.raw"].map { try decode(folder.appendingPathComponent($0)) }
            let levels = tracks.map(rms)
            let difference = 20 * log10(levels[0] / levels[1])
            precondition(abs(difference - 16) < 1)
            let balanced = zip(tracks, levels).map { track, level in track.map { $0 * min(8, 0.06 / level) } }
            let mix = zip(balanced[0], balanced[1]).map(+)
            let residual = 20 * log10(rms(balanced[0]) / rms(balanced[1]))
            let peak = mix.map(abs).max()!
            precondition(abs(residual) < 0.1 && peak < 1 && mix.count == 144000)
            print("302 synthetic stereo Opus packets decoded. Level difference in dB", difference, "after balancing", residual, "mix peak", peak)
        } catch { print("Audio check failed", error); failed = true }
        if failed { exit(1) }
    }
}
