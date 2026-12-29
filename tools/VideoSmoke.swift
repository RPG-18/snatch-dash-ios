import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

// Explicit loopback accessory simulator: no claim of Wi-Fi, broadcast, provisioning or dash compatibility.
// Production DashConnection, K1GSession, encoder, NAL processor, RTP and BSD sockets run unchanged.
private struct LoopbackControlTX: DashDatagramSending {
    let socket: UDPDatagramSocket
    let destination: UInt16
    func send(
        _ data: Data, host: String, port: UInt16, codecGeneration: DashCodecGeneration?
    ) async throws -> DashDatagramSendResult {
        try await socket.send(data, host: "127.0.0.1", port: destination, codecGeneration: codecGeneration)
    }
    func close() async { await socket.close() }
}

private func incoming(_ parts: [(UInt8, UInt8, Data)]) -> Data {
    var data = Data(repeating: 0, count: 8)
    data[2] = UInt8(parts.count >> 8)
    data[3] = UInt8(parts.count & 255)
    for (type, sub, value) in parts {
        data.append(contentsOf: [type, sub, UInt8(value.count >> 8), UInt8(value.count & 255)])
        data.append(value)
    }
    data[0] = UInt8(data.count >> 8)
    data[1] = UInt8(data.count & 255)
    return data
}

// Public wire fixture from Android K1GCodecTest (Huawei capture, 2026-09-18).
private let publicModulus: Data = {
    let hex = """
        95DF7B975D9FF4E864C7468B89A205B75D3C6C773BD1E6E4E3A200595ACA2C03
        6836518AA7AE5C519CA8DA31CCD9AF8195FE1FC936122AFC6D7A7F380461C3A8
        31D22C8DFC1AC72F1CC9B5637B7C2AB660E5097EFE7F7D389471C7BF06E7F4B
        C206FA9087F190D6E5AC00DB0C48D8020A93C477DBC3B49AA64EEAB699246BD7B
        """.filter { !$0.isWhitespace }
    var bytes = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let end = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index..<end], radix: 16)!)
        index = end
    }
    return bytes
}()

private actor Accessory {
    let socket: UDPDatagramSocket
    let phonePort: UInt16
    private var sentKey = false
    private(set) var controls = 0
    private(set) var acknowledgements = 0
    init(socket: UDPDatagramSocket, phonePort: UInt16) { self.socket = socket; self.phonePort = phonePort }
    func run() async throws {
        while !Task.isCancelled {
            let packet = try await socket.receive().data
            controls += 1
            if !sentKey {
                sentKey = true
                try await reply([(7,0,publicModulus),(7,3,Data([1,0,1]))])
            }
            var offset = 17
            while offset + 4 <= packet.count {
                let type = packet[offset], sub = packet[offset+1]
                let length = Int(packet[offset+2]) << 8 | Int(packet[offset+3])
                guard offset + 4 + length <= packet.count else { throw DashVideoError.invalidOutput("control length") }
                if type == 8 && sub == 0 { try await reply([(7,1,Data([1]))]) }
                if type == 6 && sub == 0x80 { acknowledgements += 1 }
                offset += 4 + length
            }
            try await reply([(9,1,Data([1]))])
        }
    }
    func button() async throws { try await reply([(6,0x80,Data([0x13]))]) }
    private func reply(_ parts: [(UInt8, UInt8, Data)]) async throws {
        try await socket.send(incoming(parts), host: "127.0.0.1", port: phonePort)
    }
}

private final class DecodeStats: @unchecked Sendable {
    // Decompression callbacks may run on codec threads; only this small result set is shared.
    private let lock = NSLock()
    private var values: [UInt64] = []
    private var failures: [OSStatus] = []
    func append(status: OSStatus, image: CVPixelBuffer?) {
        guard status == 0, let image else { lock.withLock { failures.append(status) }; return }
        precondition(CVPixelBufferGetWidth(image) == 526 && CVPixelBufferGetHeight(image) == 300)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let p = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
        var hash: UInt64 = 5381
        for y in stride(from: 0, to: 300, by: 19) {
            for x in stride(from: 0, to: 526, by: 23) { hash = hash &* 33 &+ UInt64(p[y * CVPixelBufferGetBytesPerRow(image) + x * 4]) }
        }
        lock.withLock { values.append(hash) }
    }
    var result: (Int, Int, [OSStatus]) { lock.withLock { (values.count, Set(values).count, failures) } }
}

private actor VideoReceiver {
    private let socket: UDPDatagramSocket
    private let stats = DecodeStats()
    private var decoder: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data(), fragment = Data()
    private var nals: [Data] = []
    private var previousTimestamp: UInt32?
    private var previousSequence: UInt16?
    private var firstTimestamp: UInt32?
    private var byteCount = 0
    private var frameCount = 0
    private var keyFrames: [Int] = []
    private var parameterHistory: [Data] = []
    init(socket: UDPDatagramSocket) { self.socket = socket }

    func run(until target: Int) async throws {
        while frameCount < target {
            let data = try await socket.receive().data
            guard data.count > 12, data[0] == 0x80, data[1] & 127 == 96 else { throw DashVideoError.invalidOutput("RTP header") }
            let seq = UInt16(data[2]) << 8 | UInt16(data[3])
            if let previousSequence { precondition(seq == previousSequence &+ 1) }
            previousSequence = seq
            let timestamp = data[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let payload = Data(data.dropFirst(12))
            byteCount += payload.count
            if payload[0] & 31 == 28 {
                guard payload.count > 2 else { throw DashVideoError.invalidOutput("FU-A") }
                if payload[1] & 0x80 != 0 { fragment = Data([(payload[0] & 0xe0) | (payload[1] & 31)]) }
                fragment.append(payload.dropFirst(2))
                if payload[1] & 0x40 != 0 { nals.append(fragment); fragment = Data() }
            } else {
                // Dash-specific short bundle begins with raw SPS and embeds start codes for PPS/IDR.
                var begin = 0, index = 0
                while index + 4 <= payload.count {
                    if payload[index..<index+4].elementsEqual([0,0,0,1]) {
                        if index > begin { nals.append(Data(payload[begin..<index])) }
                        index += 4; begin = index
                    } else { index += 1 }
                }
                if begin < payload.count { nals.append(Data(payload[begin...])) }
            }
            if data[1] & 0x80 != 0 {
                if let previousTimestamp { precondition(timestamp &- previousTimestamp > 0 && timestamp &- previousTimestamp < 900000) }
                if firstTimestamp == nil { firstTimestamp = timestamp }
                previousTimestamp = timestamp
                try decode(timestamp: timestamp)
                frameCount += 1
                nals.removeAll(keepingCapacity: true)
            }
        }
        if let decoder { try status(VTDecompressionSessionWaitForAsynchronousFrames(decoder), "decoder drain") }
    }

    private func decode(timestamp: UInt32) throws {
        var vcl = Data()
        var key = false
        for nal in nals {
            switch nal[0] & 31 {
            case 7: sps = nal
            case 8: pps = nal
            case 5: key = true; fallthrough
            case 1...4:
                var count = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &count) { vcl.append(contentsOf: $0) }
                vcl.append(nal)
            default: break
            }
        }
        guard !vcl.isEmpty else { throw DashVideoError.invalidOutput("missing VCL") }
        if key { keyFrames.append(frameCount) }
        if format == nil {
            guard sps.count > 3, !pps.isEmpty else { throw DashVideoError.invalidOutput("missing parameter sets") }
            parameterHistory.append(sps)
            print("wire SPS=\(sps.map { String(format: "%02x", $0) }.joined())")
            try sps.withUnsafeBytes { a in
                try pps.withUnsafeBytes { b in
                    let pointers = [a.baseAddress!.assumingMemoryBound(to: UInt8.self), b.baseAddress!.assumingMemoryBound(to: UInt8.self)]
                    try status(CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: [sps.count,pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format), "format")
                }
            }
            var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { ref, _, code, _, image, _, _ in
                Unmanaged<DecodeStats>.fromOpaque(ref!).takeUnretainedValue().append(status: code, image: image)
            }, decompressionOutputRefCon: Unmanaged.passUnretained(stats).toOpaque())
            try status(VTDecompressionSessionCreate(allocator: nil, formatDescription: format!, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary, outputCallback: &callback, decompressionSessionOut: &decoder), "decoder")
        }
        let block = try Self.makeBlock(vcl)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(timestamp &- firstTimestamp!), timescale: 90000), decodeTimeStamp: .invalid)
        var size = vcl.count
        try status(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), "sample")
        try status(VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample!, flags: [], frameRefcon: nil, infoFlagsOut: nil), "decode")
    }
    func finish() throws {
        let result = stats.result
        precondition(result.0 == frameCount && result.1 > 8 && result.2.isEmpty)
        precondition(keyFrames.first == 0)
        for pair in zip(keyFrames, keyFrames.dropFirst()) { precondition(pair.1-pair.0 <= 8) }
        let elapsed = Double((previousTimestamp ?? 0) &- (firstTimestamp ?? 0)) / 90000
        print("decoded=\(result.0) distinct=\(result.1) IDR=\(keyFrames) payloadBytes=\(byteCount) timelineBitrate=\(Int(Double(byteCount*8)/max(elapsed,0.001)))")
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
    }
    private nonisolated func status(_ code: OSStatus, _ name: String) throws {
        guard code == 0 else { throw DashVideoError.codec(name,code) }
    }

    private nonisolated static func makeBlock(_ data: Data) throws -> sending CMBlockBuffer {
        var block: CMBlockBuffer?
        let created = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block)
        guard created == 0, let block else { throw DashVideoError.codec("block", created) }
        let copied = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                         offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == 0 else { throw DashVideoError.codec("copy", copied) }
        return block
    }
}

@main
struct VideoSmoke {
    private static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let code = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return code == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
    static func main() async throws {
        guard let runCount = Int(ProcessInfo.processInfo.environment["VIDEO_SMOKE_RUNS"] ?? "3"),
            (1...20).contains(runCount)
        else { throw DashVideoError.invalidOutput("VIDEO_SMOKE_RUNS must be 1...20") }
        let timeout = Task {
            try await Task.sleep(for: .seconds(runCount * 30))
            print("Video smoke timed out")
            exit(2)
        }
        defer { timeout.cancel() }
        let index = if_nametoindex("lo0")
        let link = try DashLink(ssid: "video-smoke", interfaceName: "lo0", interfaceIndex: index, address: "127.0.0.1", netmask: "255.0.0.0")
        for run in 0..<runCount {
            let phoneRX = try await UDPDatagramSocket.open(interfaceIndex: index)
            let phoneTX = try await UDPDatagramSocket.open(interfaceIndex: index)
            let peerSocket = try await UDPDatagramSocket.open(interfaceIndex: index)
            let videoRX = try await UDPDatagramSocket.open(interfaceIndex: index)
            let control = DashUDPTransport(link: link, controlRemotePort: peerSocket.localPort, transmitter: LoopbackControlTX(socket: phoneTX, destination: peerSocket.localPort), receiver: phoneRX)
            let peer = Accessory(socket: peerSocket, phonePort: phoneRX.localPort)
            let peerTask = Task { try await peer.run() }
            let receiver = VideoReceiver(socket: videoRX)
            let receiveTask = Task { try await receiver.run(until: 24) }
            let gate = DashTrafficGate()
            let session = K1GSession(ssid: link.ssid, transport: control, link: link, rtpFactory: { _, host in
                let socket = try await UDPDatagramSocket.open(interfaceIndex: index, trafficGate: gate)
                return RTPStream(
                    send: { data, generation in
                        try await socket.send(data, host: host, port: videoRX.localPort, codecGeneration: generation)
                    },
                    closeTransport: { await socket.close() }
                )
            })
            let handle = DashSessionHandle(run: { try await session.run() }, close: { await session.close(farewell: $0) }, events: {
                let events = await session.events()
                let (stream, continuation) = AsyncStream<DashSessionHandle.Signal>.makeStream()
                let forward = Task {
                    for await event in events {
                        switch event {
                        case .projectionStarted: continuation.yield(.projection(true))
                        case .projectionStopped: continuation.yield(.projection(false))
                        case .failed(let reason): continuation.yield(.ended(reason))
                        case .button(let code): continuation.yield(.button(code))
                        default: break
                        }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in forward.cancel() }
                return stream
            }, setTrafficPaused: { gate.setPaused($0) }, updateMedia: { await session.updateMedia($0, requireProjection: true) }, video: DashVideoDestination(start: { try await session.startProjection() }, stop: { await session.stopProjection() }, configure: { await session.updateCodecConfiguration($0) }, enqueue: { await session.enqueue($0) }), terminalFailure: { await session.terminalFailureReason() })
            let connection = DashConnection(services: DashConnectionServices(join: { _,_ in }, link: { _ in link }, open: { _ in handle }))
            let observation = Task {
                for await state in await connection.updates() {
                    print("run=\(run) phase=\(state.phase) video=\(state.videoState)")
                    if case .failed(let reason) = state.videoState {
                        print("Video smoke producer failed: \(reason)")
                        exit(2)
                    }
                }
            }
            defer { observation.cancel() }
            await connection.connect(ssid: link.ssid, password: "")
            for await state in await connection.updates() {
                if state.phase == .failed { fatalError(state.message) }
                if state.phase == .ready { break }
            }
            let clock = ContinuousClock()
            let origin = clock.now
            let source = DashFrameSource(speed: {
                let elapsed = origin.duration(to: clock.now).components.seconds
                return elapsed >= 2 && elapsed < 8 ? 3 : 0
            }, draw: { buffer, pts in
                let phase = Int(pts.components.seconds * 1000 + pts.components.attoseconds / 1_000_000_000_000_000)
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let p = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
                let row = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<300 {
                    for x in 0..<526 {
                        let offset = y*row+x*4
                        if phase < 4000 {
                            // Truly static scene, including during the idle -> moving transition.
                            p[offset] = 40
                            p[offset+1] = 120
                            p[offset+2] = 200
                        } else if phase < 6000 {
                            // Moving high-contrast bars.
                            p[offset] = ((x + phase/10) / 24).isMultiple(of: 2) ? 220 : 20
                            p[offset+1] = UInt8((y + phase/20) % 256)
                            p[offset+2] = UInt8((x + phase/30) % 256)
                        } else {
                            // Detailed scene stresses the requested average bitrate, not a presumed cap.
                            p[offset] = UInt8((x*17+y*31+phase/11) % 256)
                            p[offset+1] = UInt8((x+y+phase/20) % 256)
                            p[offset+2] = UInt8((x+y+phase/30) % 256)
                        }
                        p[offset+3] = 255
                    }
                }
                return true
            })
            try await connection.startProjection(source: source)
            try await peer.button()
            await session.updateMedia(K1GMediaSnapshot(title: "Smoke", album: "", artist: "", playback: .playing, artworkJPEG: Data([0xff,0xd8,0xff,0xd9])))
            await connection.setForeground(false)
            await connection.setForeground(true)
            // Stall only video long enough to exercise the existing bounded RTP queue.
            try await Task.sleep(for: .seconds(2))
            gate.setPaused(true)
            try await Task.sleep(for: .seconds(2))
            gate.setPaused(false)
            try await receiveTask.value
            await connection.stopProjection()
            await connection.disconnect()
            try await receiver.finish()
            let controls = await peer.controls
            let acknowledgements = await peer.acknowledgements
            precondition(controls > 10 && acknowledgements > 0)
            await peerSocket.close()
            peerTask.cancel()
            _ = await peerTask.result
            await videoRX.close()
            print("PASS run=\(run) app-owned source -> K1G -> RTP/UDP -> independent decoder; control and button ACK observed; residentBytes=\(residentBytes())")
        }
    }
}
