import Foundation

/// Bộ ghi âm cuộc gọi VoIP 2 chiều thực thụ (TX Micro + RX Đầu dây kia).
/// Ghi trực tiếp định dạng WAV 8000 Hz 16-bit PCM (Mono gộp 2 chiều hoặc Stereo 2 kênh tách biệt),
/// an toàn dữ liệu ngay cả khi cuộc gọi ngắt đột ngột.
final class CallRecorderEngine {
    private let queue = DispatchQueue(label: "com.voipcallrec.recorder", qos: .utility)
    private var fileHandle: FileHandle?
    private var currentFileURL: URL?
    private var isRecordingFlag: Bool = false
    private var stereoMode: Bool = false
    private var dataBytesWritten: UInt32 = 0
    private var startDate: Date?

    // Hàng đợi mẫu PCM 8000 Hz Int16 cho 2 luồng
    private var txBuffer: [Int16] = []
    private var rxBuffer: [Int16] = []
    private var flushTimer: DispatchSourceTimer?

    private let sampleRate: UInt32 = 8000
    private let frameSize: Int = 160 // 20ms @ 8000 Hz

    static var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CallRecordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    var isRecording: Bool {
        queue.sync { isRecordingFlag }
    }

    func startRecording(contactLabel: String, stereo: Bool) -> URL? {
        queue.sync {
            if isRecordingFlag {
                stopInternal()
            }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd_HHmmss"
            let stamp = fmt.string(from: Date())
            let safeName = CallFormatters.sanitizeFileComponent(contactLabel)
            let channelTag = stereo ? "2ch" : "mix"
            let fileName = "Call_\(safeName)_\(stamp)_\(channelTag).wav"
            let url = Self.recordingsDirectory.appendingPathComponent(fileName)

            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: url) else {
                return nil
            }

            stereoMode = stereo
            dataBytesWritten = 0
            txBuffer.removeAll(keepingCapacity: true)
            rxBuffer.removeAll(keepingCapacity: true)
            currentFileURL = url
            fileHandle = handle
            startDate = Date()
            isRecordingFlag = true

            // Ghi 44-byte WAV header tạm thời
            let header = makeWAVHeader(dataSize: 0, sampleRate: sampleRate, channels: stereo ? 2 : 1)
            try? handle.write(contentsOf: header)

            // Timer 20ms đồng bộ trộn & ghi 2 luồng TX + RX
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                self?.mixAndWriteFrame()
            }
            flushTimer = timer
            timer.resume()

            return url
        }
    }

    func pushLocalTX(_ samples: [Int16]) {
        queue.async { [weak self] in
            guard let self, self.isRecordingFlag else { return }
            self.txBuffer.append(contentsOf: samples)
            if self.txBuffer.count > 8000 {
                self.txBuffer.removeFirst(self.txBuffer.count - 3200)
            }
        }
    }

    func pushRemoteRX(_ samples: [Int16]) {
        queue.async { [weak self] in
            guard let self, self.isRecordingFlag else { return }
            self.rxBuffer.append(contentsOf: samples)
            if self.rxBuffer.count > 8000 {
                self.rxBuffer.removeFirst(self.rxBuffer.count - 3200)
            }
        }
    }

    @discardableResult
    func stopRecording() -> (url: URL, duration: Double)? {
        queue.sync {
            stopInternal()
        }
    }

    private func stopInternal() -> (url: URL, duration: Double)? {
        guard isRecordingFlag else { return nil }
        isRecordingFlag = false
        flushTimer?.cancel()
        flushTimer = nil

        // Ghi nốt phần mẫu còn tồn trong buffer
        while txBuffer.count >= frameSize || rxBuffer.count >= frameSize {
            mixAndWriteFrame()
        }

        let channels: UInt16 = stereoMode ? 2 : 1
        if let handle = fileHandle {
            let finalHeader = makeWAVHeader(dataSize: dataBytesWritten, sampleRate: sampleRate, channels: channels)
            try? handle.seek(toOffset: 0)
            try? handle.write(contentsOf: finalHeader)
            try? handle.synchronize()
            try? handle.close()
        }
        fileHandle = nil

        let bytesPerSecond = Double(sampleRate) * Double(channels) * 2.0
        let duration = bytesPerSecond > 0 ? Double(dataBytesWritten) / bytesPerSecond : 0
        let url = currentFileURL
        currentFileURL = nil
        txBuffer.removeAll()
        rxBuffer.removeAll()

        if let url {
            if duration < 0.25 {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return (url, duration)
        }
        return nil
    }

    private func mixAndWriteFrame() {
        guard isRecordingFlag, let handle = fileHandle else { return }

        var tx = [Int16](repeating: 0, count: frameSize)
        if txBuffer.count >= frameSize {
            tx = Array(txBuffer.prefix(frameSize))
            txBuffer.removeFirst(frameSize)
        } else if !txBuffer.isEmpty {
            for i in 0..<txBuffer.count { tx[i] = txBuffer[i] }
            txBuffer.removeAll(keepingCapacity: true)
        }

        var rx = [Int16](repeating: 0, count: frameSize)
        if rxBuffer.count >= frameSize {
            rx = Array(rxBuffer.prefix(frameSize))
            rxBuffer.removeFirst(frameSize)
        } else if !rxBuffer.isEmpty {
            for i in 0..<rxBuffer.count { rx[i] = rxBuffer[i] }
            rxBuffer.removeAll(keepingCapacity: true)
        }

        var pcmData: Data
        if stereoMode {
            // Stereo: Kênh Trái = Micro của bạn (TX), Kênh Phải = Đầu dây kia (RX)
            var interleaved = [Int16](repeating: 0, count: frameSize * 2)
            for i in 0..<frameSize {
                interleaved[i * 2] = tx[i]
                interleaved[i * 2 + 1] = rx[i]
            }
            pcmData = interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        } else {
            // Mono gộp 2 chiều với soft-clipping chống rè
            var mixed = [Int16](repeating: 0, count: frameSize)
            for i in 0..<frameSize {
                let sum = Int32(tx[i]) + Int32(rx[i])
                if sum > 32767 {
                    mixed[i] = 32767
                } else if sum < -32768 {
                    mixed[i] = -32768
                } else {
                    mixed[i] = Int16(sum)
                }
            }
            pcmData = mixed.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        do {
            try handle.write(contentsOf: pcmData)
            dataBytesWritten &+= UInt32(pcmData.count)
        } catch {
            print("CallRecorder write error: \(error.localizedDescription)")
        }
    }

    private func makeWAVHeader(dataSize: UInt32, sampleRate: UInt32, channels: UInt16) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let riffChunkSize = 36 &+ dataSize

        var d = Data(capacity: 44)
        d.append(contentsOf: "RIFF".utf8)
        d.append(littleEndian: riffChunkSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        d.append(littleEndian: UInt32(16))
        d.append(littleEndian: UInt16(1)) // PCM
        d.append(littleEndian: channels)
        d.append(littleEndian: sampleRate)
        d.append(littleEndian: byteRate)
        d.append(littleEndian: blockAlign)
        d.append(littleEndian: bitsPerSample)
        d.append(contentsOf: "data".utf8)
        d.append(littleEndian: dataSize)
        return d
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
