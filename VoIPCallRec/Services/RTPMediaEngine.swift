import AVFoundation
import Foundation

/// Engine âm thanh RTP + AVAudioEngine (AEC lọc vọng phần cứng) + gửi/nhận G.711 (PCMU/PCMA)
/// + cung cấp 2 luồng âm thanh TX & RX trực tiếp cho CallRecorderEngine.
final class RTPMediaEngine {
    private let rtpSocket = UDPSocket(label: "com.voipcallrec.rtp.udp")
    private let audioQueue = DispatchQueue(label: "com.voipcallrec.media.audio", qos: .userInteractive)

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!

    private var remoteHost: String = ""
    private var remotePort: UInt16 = 0
    private var activeCodec: AudioCodec = .pcmu

    private var rtpSeq: UInt16 = UInt16.random(in: 1000...60000)
    private var rtpTimestamp: UInt32 = UInt32.random(in: 1000...100000)
    private let rtpSSRC: UInt32 = UInt32.random(in: 1...UInt32.max)

    private var txAccumulator: [Int16] = []
    private var isRunning: Bool = false
    private var isTestEchoMode: Bool = false

    // Hàng đợi trễ ~0.7s cho chế độ gọi thử Echo (mô phỏng đầu dây bên kia nói lại)
    private var echoDelayQueue: [[Int16]] = []
    private var echoBeepCounter: Int = 0
    private var echoPhase: Double = 0

    // Bộ tạo nhạc chuông chờ (ringback) khi đang đổ chuông
    private var ringbackTimer: DispatchSourceTimer?
    private var ringbackPhase1: Double = 0
    private var ringbackPhase2: Double = 0
    private var ringbackTick: Int = 0

    var isMuted: Bool = false
    var isOnHold: Bool = false

    weak var recorder: CallRecorderEngine?
    var onAudioLevels: ((Float, Float) -> Void)?

    private var lastLevelReportTime: CFAbsoluteTime = 0
    private var latestTXLevel: Float = 0
    private var latestRXLevel: Float = 0

    init() {
        rtpSocket.onReceive = { [weak self] data, _, _ in
            self?.handleIncomingRTPPacket(data)
        }
    }

    deinit {
        stop()
    }

    /// Mở sẵn cổng UDP RTP cục bộ để quảng bá trong gói tin SIP SDP.
    func prepareLocalPort() -> UInt16 {
        if rtpSocket.localPort > 0 {
            return rtpSocket.localPort
        }
        // Ưu tiên cổng chẵn trong dải RTP chuẩn 16000..26000
        for _ in 0..<12 {
            let candidate = UInt16(Int.random(in: 8000...13000) * 2)
            if rtpSocket.bind(port: candidate) {
                return rtpSocket.localPort
            }
        }
        _ = rtpSocket.bind(port: 0)
        return rtpSocket.localPort
    }

    func updateRemoteEndpoint(host: String, port: UInt16, codec: AudioCodec) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.remoteHost = host
            self.remotePort = port
            self.activeCodec = codec
            self.rtpSocket.clearDNSCache()
        }
    }

    func startMedia(
        remoteHost: String,
        remotePort: UInt16,
        codec: AudioCodec,
        speakerEnabled: Bool,
        testEchoMode: Bool = false
    ) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stopRingbackInternal()

            self.remoteHost = remoteHost
            self.remotePort = remotePort
            self.activeCodec = codec
            self.isTestEchoMode = testEchoMode
            self.echoDelayQueue.removeAll()
            self.echoBeepCounter = 0

            if self.isRunning {
                self.applySpeakerInternal(speakerEnabled)
                return
            }

            if !testEchoMode && self.rtpSocket.localPort == 0 {
                _ = self.prepareLocalPort()
            }

            self.configureCallAudioSession(speakerEnabled: speakerEnabled)
            self.startAudioEngineInternal()
        }
    }

    func startRingbackTone(speakerEnabled: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.configureCallAudioSession(speakerEnabled: speakerEnabled)
            if self.engine == nil {
                let eng = AVAudioEngine()
                let player = AVAudioPlayerNode()
                eng.attach(player)
                eng.connect(player, to: eng.mainMixerNode, format: self.playbackFormat)
                try? eng.start()
                player.play()
                self.engine = eng
                self.playerNode = player
            }
            self.stopRingbackInternal()
            self.ringbackTick = 0
            let timer = DispatchSource.makeTimerSource(queue: self.audioQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                self?.emitRingbackFrame()
            }
            self.ringbackTimer = timer
            timer.resume()
        }
    }

    func stopRingbackTone() {
        audioQueue.async { [weak self] in
            self?.stopRingbackInternal()
        }
    }

    func setSpeaker(_ enabled: Bool) {
        audioQueue.async { [weak self] in
            self?.applySpeakerInternal(enabled)
        }
    }

    func sendDTMF(_ digit: Character) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            // Phát tiếng bíp DTMF phản hồi tại tai nghe/loa
            if let (f1, f2) = G711Codec.dtmfFrequencies(for: digit) {
                self.playLocalTone(freq1: f1, freq2: f2, durationMs: 120, gain: 0.22)
            }
            // Gửi gói RFC 2833 telephone-event (payload type 101) qua RTP nếu đang gọi SIP thật
            guard !self.isTestEchoMode,
                  !self.remoteHost.isEmpty,
                  self.remotePort > 0,
                  let code = G711Codec.dtmfEventCode(for: digit) else {
                return
            }
            let eventTimestamp = self.rtpTimestamp
            for i in 0..<5 {
                let isEnd = (i >= 3)
                let duration = UInt16((i + 1) * 160)
                var payload = Data(count: 4)
                payload[0] = code
                payload[1] = isEnd ? 0x8A : 0x0A // End flag + volume 10
                payload[2] = UInt8((duration >> 8) & 0xFF)
                payload[3] = UInt8(duration & 0xFF)
                let packet = self.buildRTPPacket(
                    payloadType: 101,
                    marker: (i == 0),
                    timestamp: eventTimestamp,
                    payload: payload
                )
                self.rtpSocket.send(data: packet, toHost: self.remoteHost, port: self.remotePort)
            }
        }
    }

    func stop() {
        audioQueue.sync {
            stopRingbackInternal()
            isRunning = false
            isTestEchoMode = false
            txAccumulator.removeAll()
            echoDelayQueue.removeAll()

            if let eng = engine {
                eng.inputNode.removeTap(onBus: 0)
                playerNode?.stop()
                eng.stop()
            }
            playerNode = nil
            engine = nil
            rtpSocket.close()
        }
    }

    // MARK: - Audio Engine Internals

    private func configureCallAudioSession(speakerEnabled: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.allowBluetooth, .allowBluetoothA2DP]
            )
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            try session.overrideOutputAudioPort(speakerEnabled ? .speaker : .none)
        } catch {
            print("Call AVAudioSession error: \(error.localizedDescription)")
        }
    }

    private func applySpeakerInternal(_ enabled: Bool) {
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none)
        } catch {
            print("Speaker override error: \(error.localizedDescription)")
        }
    }

    private func startAudioEngineInternal() {
        if let old = engine {
            old.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            old.stop()
        }

        let eng = AVAudioEngine()
        let player = AVAudioPlayerNode()
        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: playbackFormat)

        let input = eng.inputNode
        // Bật lọc vọng phần cứng (AEC) của Apple để thu 2 chiều không bị hú loa ngoài
        try? input.setVoiceProcessingEnabled(true)

        let hwFormat = input.outputFormat(forBus: 0)
        if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                self?.processMicrophoneBuffer(buffer)
            }
        }

        do {
            try eng.start()
            player.play()
            self.engine = eng
            self.playerNode = player
            self.isRunning = true
        } catch {
            print("AVAudioEngine start error: \(error.localizedDescription)")
        }
    }

    private func processMicrophoneBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let floatData = buffer.floatChannelData else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }
        let srcRate = buffer.format.sampleRate
        guard srcRate > 0 else { return }

        let channel0 = floatData[0]
        // Resample tuyến tính từ tốc độ phần cứng (48kHz/44.1kHz/24kHz) về 8000 Hz Int16
        let ratio = srcRate / 8000.0
        let outCount = max(1, Int(Double(frameLength) / ratio))
        var resampled = [Int16](repeating: 0, count: outCount)

        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx0 = min(frameLength - 1, Int(srcPos))
            let idx1 = min(frameLength - 1, idx0 + 1)
            let frac = Float(srcPos - Double(idx0))
            let sample = channel0[idx0] * (1.0 - frac) + channel0[idx1] * frac
            let clamped = max(-1.0, min(1.0, sample))
            resampled[i] = Int16(clamped * 32767.0)
        }

        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.txAccumulator.append(contentsOf: resampled)

            while self.txAccumulator.count >= 160 {
                let rawFrame = Array(self.txAccumulator.prefix(160))
                self.txAccumulator.removeFirst(160)

                let activeFrame: [Int16] = (self.isMuted || self.isOnHold)
                    ? [Int16](repeating: 0, count: 160)
                    : rawFrame

                self.latestTXLevel = self.computeRMSLevel(activeFrame)
                self.recorder?.pushLocalTX(activeFrame)

                if self.isTestEchoMode {
                    self.processTestEchoFrame(activeFrame)
                } else if !self.remoteHost.isEmpty && self.remotePort > 0 && !self.isOnHold {
                    let encoded = G711Codec.encode(samples: activeFrame, codec: self.activeCodec)
                    let packet = self.buildRTPPacket(
                        payloadType: self.activeCodec.payloadType,
                        marker: false,
                        timestamp: self.rtpTimestamp,
                        payload: encoded
                    )
                    self.rtpTimestamp &+= 160
                    self.rtpSocket.send(data: packet, toHost: self.remoteHost, port: self.remotePort)
                }
                self.reportAudioLevelsThrottled()
            }
        }
    }

    private func processTestEchoFrame(_ txFrame: [Int16]) {
        // Trễ 35 khung (~700ms) và trộn tiếng bíp nhẹ mỗi 5 giây để mô phỏng đầu dây bên kia
        echoDelayQueue.append(txFrame)
        echoBeepCounter += 1

        var rxFrame: [Int16]
        if echoDelayQueue.count > 35 {
            rxFrame = echoDelayQueue.removeFirst().map { Int16(clamping: Int32($0) * 75 / 100) }
        } else {
            rxFrame = [Int16](repeating: 0, count: 160)
        }

        // Phát tiếng chime chào đầu cuộc gọi thử (0..0.3s) để người dùng kiểm chứng ngay luồng RX
        if echoBeepCounter <= 15 {
            let freq = (echoBeepCounter <= 7) ? 523.25 : 659.25
            for i in 0..<160 {
                let s = Int16(sin(echoPhase) * 4200.0)
                rxFrame[i] = Int16(clamping: Int32(rxFrame[i]) + Int32(s))
                echoPhase += 2.0 * Double.pi * freq / 8000.0
            }
        }

        if !isOnHold {
            latestRXLevel = computeRMSLevel(rxFrame)
            recorder?.pushRemoteRX(rxFrame)
            schedulePCMForPlayback(rxFrame)
        }
    }

    private func handleIncomingRTPPacket(_ packet: Data) {
        guard packet.count > 12 else { return }
        let b0 = packet[0]
        let version = (b0 >> 6) & 0x03
        guard version == 2 else { return }

        let csrcCount = Int(b0 & 0x0F)
        let hasExtension = (b0 & 0x10) != 0
        var headerLen = 12 + csrcCount * 4
        guard packet.count > headerLen else { return }

        if hasExtension {
            guard packet.count >= headerLen + 4 else { return }
            let extWords = (Int(packet[headerLen + 2]) << 8) | Int(packet[headerLen + 3])
            headerLen += 4 + extWords * 4
            guard packet.count > headerLen else { return }
        }

        let payloadType = packet[1] & 0x7F
        let codec: AudioCodec
        if payloadType == 0 {
            codec = .pcmu
        } else if payloadType == 8 {
            codec = .pcma
        } else {
            return // Bỏ qua telephone-event hoặc payload không hỗ trợ
        }

        let payload = packet.subdata(in: headerLen..<packet.count)
        let samples = G711Codec.decode(data: payload, codec: codec)

        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self.isOnHold else { return }
            self.latestRXLevel = self.computeRMSLevel(samples)
            self.recorder?.pushRemoteRX(samples)
            self.schedulePCMForPlayback(samples)
            self.reportAudioLevelsThrottled()
        }
    }

    private func schedulePCMForPlayback(_ samples: [Int16]) {
        guard let player = playerNode, let eng = engine, eng.isRunning else { return }
        guard let pcmBuffer = AVAudioPCMBuffer(
            pcmFormat: playbackFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return }

        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = pcmBuffer.floatChannelData?[0] {
            for i in 0..<samples.count {
                dst[i] = Float(samples[i]) / 32768.0
            }
        }
        player.scheduleBuffer(pcmBuffer, completionHandler: nil)
    }

    private func buildRTPPacket(payloadType: UInt8, marker: Bool, timestamp: UInt32, payload: Data) -> Data {
        var header = Data(count: 12)
        header[0] = 0x80 // Version 2
        header[1] = (marker ? 0x80 : 0x00) | (payloadType & 0x7F)
        let seq = rtpSeq
        rtpSeq &+= 1
        header[2] = UInt8((seq >> 8) & 0xFF)
        header[3] = UInt8(seq & 0xFF)
        header[4] = UInt8((timestamp >> 24) & 0xFF)
        header[5] = UInt8((timestamp >> 16) & 0xFF)
        header[6] = UInt8((timestamp >> 8) & 0xFF)
        header[7] = UInt8(timestamp & 0xFF)
        header[8] = UInt8((rtpSSRC >> 24) & 0xFF)
        header[9] = UInt8((rtpSSRC >> 16) & 0xFF)
        header[10] = UInt8((rtpSSRC >> 8) & 0xFF)
        header[11] = UInt8(rtpSSRC & 0xFF)
        header.append(payload)
        return header
    }

    private func emitRingbackFrame() {
        // Chuông chờ chuẩn 440+480Hz: 1 giây kêu, 2 giây im (150 khung * 20ms = 3s)
        let cycle = ringbackTick % 150
        ringbackTick += 1
        var samples = [Int16](repeating: 0, count: 160)
        if cycle < 50 {
            for i in 0..<160 {
                let s = (sin(ringbackPhase1) + sin(ringbackPhase2)) * 0.5 * 5000.0
                samples[i] = Int16(clamping: Int32(s))
                ringbackPhase1 += 2.0 * Double.pi * 440.0 / 8000.0
                ringbackPhase2 += 2.0 * Double.pi * 480.0 / 8000.0
            }
        }
        schedulePCMForPlayback(samples)
    }

    private func stopRingbackInternal() {
        ringbackTimer?.cancel()
        ringbackTimer = nil
    }

    private func playLocalTone(freq1: Double, freq2: Double, durationMs: Int, gain: Double) {
        let count = 8000 * durationMs / 1000
        var samples = [Int16](repeating: 0, count: count)
        var p1 = 0.0
        var p2 = 0.0
        for i in 0..<count {
            let s = (sin(p1) + sin(p2)) * 0.5 * gain * 32767.0
            samples[i] = Int16(clamping: Int32(s))
            p1 += 2.0 * Double.pi * freq1 / 8000.0
            p2 += 2.0 * Double.pi * freq2 / 8000.0
        }
        schedulePCMForPlayback(samples)
    }

    private func computeRMSLevel(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let norm = Double(s) / 32768.0
            sumSq += norm * norm
        }
        let rms = sqrt(sumSq / Double(samples.count))
        return Float(min(1.0, rms * 3.5))
    }

    private func reportAudioLevelsThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastLevelReportTime >= 0.08 else { return }
        lastLevelReportTime = now
        let tx = latestTXLevel
        let rx = latestRXLevel
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevels?(tx, rx)
        }
    }
}
