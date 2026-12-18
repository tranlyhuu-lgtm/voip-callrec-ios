import AVFoundation
import CallKit
import Contacts
import Foundation
import UIKit

@MainActor
final class VoIPCallManager: NSObject, ObservableObject {
    static let shared = VoIPCallManager()

    // MARK: - Published State

    @Published var sipConfig: SIPAccountConfig = SIPAccountConfig()
    @Published var registrationState: SIPRegistrationState = .unconfigured
    @Published var sipLogs: [String] = []

    @Published var callPhase: CallPhase = .idle
    @Published var activeCall: ActiveCallSession?
    @Published var callElapsedSeconds: Int = 0

    // Trạng thái trong cuộc gọi
    @Published var isMuted: Bool = false
    @Published var isSpeakerOn: Bool = false
    @Published var isOnHold: Bool = false
    @Published var isRecordingCall: Bool = false
    @Published var recordingElapsedSeconds: Int = 0
    @Published var localAudioLevel: Float = 0
    @Published var remoteAudioLevel: Float = 0

    // Cài đặt ghi âm
    @Published var autoRecordEnabled: Bool = true {
        didSet { UserDefaults.standard.set(autoRecordEnabled, forKey: Keys.autoRecord) }
    }
    @Published var stereoRecordingEnabled: Bool = false {
        didSet { UserDefaults.standard.set(stereoRecordingEnabled, forKey: Keys.stereoRec) }
    }

    // Lịch sử, Ghi âm & Danh bạ
    @Published var callLogs: [CallLogItem] = []
    @Published var recordings: [CallRecordingItem] = []
    @Published var contacts: [PhoneContactItem] = []
    @Published var contactsAuthorized: Bool = false

    // Trình phát lại file ghi âm
    @Published var playingRecordingID: String?
    @Published var isPlaybackPlaying: Bool = false
    @Published var playbackCurrentTime: Double = 0
    @Published var playbackDuration: Double = 0
    @Published var playbackRate: Float = 1.0

    @Published var toastMessage: String?

    // MARK: - Engines & CallKit

    private let sipEngine = SIPClientEngine()
    private let mediaEngine = RTPMediaEngine()
    private let recorderEngine = CallRecorderEngine()

    private let callController = CXCallController()
    private var callKitProvider: CXProvider?

    private var callTimer: Timer?
    private var playbackTimer: Timer?
    private var audioPlayer: AVAudioPlayer?

    private var pendingIncomingSDP: (host: String, port: UInt16, codec: AudioCodec)?
    private var currentRecordingFileName: String?

    private enum Keys {
        static let sipConfig = "voipcallrec_sip_config"
        static let autoRecord = "voipcallrec_auto_record"
        static let stereoRec = "voipcallrec_stereo_rec"
        static let callLogs = "voipcallrec_call_logs"
    }

    private override init() {
        super.init()
        loadSettings()
        setupCallKit()

        sipEngine.delegate = self
        mediaEngine.recorder = recorderEngine
        mediaEngine.onAudioLevels = { [weak self] tx, rx in
            Task { @MainActor [weak self] in
                self?.localAudioLevel = tx
                self?.remoteAudioLevel = rx
            }
        }

        refreshRecordings()
        checkContactsStatus()
        if sipConfig.isConfigured {
            connectSIP()
        }
    }

    // MARK: - CallKit Setup

    private func setupCallKit() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.supportedHandleTypes = [.generic, .phoneNumber]
        config.includesCallsInRecents = true

        let provider = CXProvider(configuration: config)
        provider.setDelegate(self, queue: DispatchQueue.main)
        self.callKitProvider = provider
    }

    // MARK: - SIP Account

    func saveAndConnectSIP(_ config: SIPAccountConfig) {
        sipConfig = config
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Keys.sipConfig)
        }
        connectSIP()
    }

    func connectSIP() {
        guard sipConfig.isConfigured else {
            registrationState = .unconfigured
            return
        }
        sipEngine.register(account: sipConfig)
    }

    func disconnectSIP() {
        sipEngine.disconnect()
    }

    // MARK: - Outgoing & Test Calls

    func startCall(to rawTarget: String, displayName: String? = nil) {
        let cleaned = CallFormatters.normalizePhoneNumber(rawTarget)
        guard !cleaned.isEmpty else {
            showToast("Vui lòng nhập số điện thoại hoặc địa chỉ SIP")
            return
        }
        guard !callPhase.isActive else {
            showToast("Đang có cuộc gọi hoạt động")
            return
        }

        // Phím tắt *99: Gọi thử Echo kiểm tra ghi âm 2 chiều không cần máy chủ SIP
        if cleaned == "*99" {
            startTestEchoCall()
            return
        }

        guard sipConfig.isConfigured else {
            showToast("Chưa cấu hình tài khoản SIP. Hãy bấm *99 để gọi thử hoặc nhập SIP ở tab Cài đặt.")
            return
        }

        stopRecordingPlayback()

        let resolvedName = displayName ?? lookupContactName(for: cleaned) ?? cleaned
        let callUUID = UUID()

        requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.showToast("Cần cấp quyền Micro trong Cài đặt iPhone để gọi và ghi âm")
                return
            }

            let session = ActiveCallSession(
                id: callUUID,
                remoteAddress: cleaned,
                displayName: resolvedName,
                direction: .outgoing,
                startedAt: Date(),
                connectedAt: nil,
                isTestCall: false,
                codecName: self.sipConfig.preferredCodec.rawValue
            )
            self.activeCall = session
            self.callPhase = .dialing
            self.resetInCallFlags()

            let localRTPPort = self.mediaEngine.prepareLocalPort()
            self.mediaEngine.startRingbackTone(speakerEnabled: self.isSpeakerOn)

            // Báo CallKit cuộc gọi đi (nếu có)
            let handle = CXHandle(type: .generic, value: cleaned)
            let startAction = CXStartCallAction(call: callUUID, handle: handle)
            startAction.contactIdentifier = resolvedName
            self.callController.request(CXTransaction(action: startAction)) { error in
                if let error {
                    print("CallKit startCall notice: \(error.localizedDescription)")
                }
            }

            self.sipEngine.startOutgoingCall(target: cleaned, localRTPPort: localRTPPort)
        }
    }

    /// Gọi thử Echo nội bộ để người dùng kiểm tra ngay ghi âm 2 chiều & toàn bộ màn hình gọi mà chưa cần server SIP.
    func startTestEchoCall() {
        guard !callPhase.isActive else { return }
        stopRecordingPlayback()

        requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.showToast("Cần cấp quyền Micro để thử ghi âm cuộc gọi 2 chiều")
                return
            }

            let callUUID = UUID()
            let session = ActiveCallSession(
                id: callUUID,
                remoteAddress: "*99 (Echo Test)",
                displayName: "Kiểm tra Ghi âm 2 chiều",
                direction: .testEcho,
                startedAt: Date(),
                connectedAt: Date(),
                isTestCall: true,
                codecName: "PCM 8kHz Echo"
            )
            self.activeCall = session
            self.callPhase = .connected
            self.resetInCallFlags()
            self.isSpeakerOn = true

            self.mediaEngine.startMedia(
                remoteHost: "",
                remotePort: 0,
                codec: .pcmu,
                speakerEnabled: true,
                testEchoMode: true
            )
            self.startCallDurationTimer()

            if self.autoRecordEnabled {
                self.startCallRecording()
            }
            self.showToast("Đang gọi thử Echo — Hãy nói thử, máy sẽ vọng lại & ghi âm 2 chiều")
        }
    }

    func answerIncomingCall() {
        guard callPhase == .incomingRinging, var call = activeCall else { return }
        stopRecordingPlayback()

        requestMicrophonePermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.declineIncomingCall()
                self.showToast("Cần quyền Micro để nghe cuộc gọi")
                return
            }

            let localRTPPort = self.mediaEngine.prepareLocalPort()
            self.sipEngine.answerIncomingCall(localRTPPort: localRTPPort)

            let remote = self.pendingIncomingSDP ?? (self.sipConfig.server, 0, self.sipConfig.preferredCodec)
            call.connectedAt = Date()
            call.codecName = remote.codec.rawValue
            self.activeCall = call
            self.callPhase = .connected

            self.mediaEngine.startMedia(
                remoteHost: remote.host,
                remotePort: remote.port,
                codec: remote.codec,
                speakerEnabled: self.isSpeakerOn,
                testEchoMode: false
            )
            self.startCallDurationTimer()
            if self.autoRecordEnabled {
                self.startCallRecording()
            }
        }
    }

    func declineIncomingCall() {
        guard callPhase == .incomingRinging else { return }
        sipEngine.declineIncomingCall()
        finishCall(reason: "Đã từ chối cuộc gọi", markAsMissed: false)
    }

    func hangupCall() {
        guard let call = activeCall else {
            callPhase = .idle
            return
        }
        if !call.isTestCall {
            if callPhase == .incomingRinging {
                sipEngine.declineIncomingCall()
            } else {
                sipEngine.hangupCurrentCall()
            }
            let endAction = CXEndCallAction(call: call.id)
            callController.request(CXTransaction(action: endAction)) { _ in }
        }
        finishCall(reason: "Đã kết thúc cuộc gọi", markAsMissed: false)
    }

    // MARK: - In-Call Controls (Mute, Speaker, Hold, DTMF, Record Toggle)

    func toggleMute() {
        isMuted.toggle()
        mediaEngine.isMuted = isMuted
    }

    func toggleSpeaker() {
        isSpeakerOn.toggle()
        mediaEngine.setSpeaker(isSpeakerOn)
    }

    func toggleHold() {
        isOnHold.toggle()
        mediaEngine.isOnHold = isOnHold
    }

    func sendDTMF(_ digit: Character) {
        mediaEngine.sendDTMF(digit)
    }

    func toggleCallRecording() {
        if isRecordingCall {
            stopCallRecording(showNotice: true)
        } else {
            startCallRecording()
        }
    }

    private func startCallRecording() {
        guard !isRecordingCall, let call = activeCall else { return }
        if let url = recorderEngine.startRecording(contactLabel: call.displayName, stereo: stereoRecordingEnabled) {
            currentRecordingFileName = url.lastPathComponent
            isRecordingCall = true
            recordingElapsedSeconds = 0
        } else {
            showToast("Không thể khởi tạo file ghi âm")
        }
    }

    private func stopCallRecording(showNotice: Bool) {
        guard isRecordingCall else { return }
        isRecordingCall = false
        if let result = recorderEngine.stopRecording() {
            currentRecordingFileName = result.url.lastPathComponent
            refreshRecordings()
            if showNotice {
                showToast("Đã lưu ghi âm (\(CallFormatters.formatDuration(result.duration)))")
            }
        }
    }

    private func finishCall(reason: String, markAsMissed: Bool) {
        callTimer?.invalidate()
        callTimer = nil
        mediaEngine.stop()

        let savedRecFile = currentRecordingFileName
        if isRecordingCall {
            stopCallRecording(showNotice: false)
        }

        if let call = activeCall {
            let duration: TimeInterval
            if let connected = call.connectedAt {
                duration = max(0, Date().timeIntervalSince(connected))
            } else {
                duration = 0
            }
            let logDirection: CallDirection = markAsMissed ? .missed : call.direction
            let logItem = CallLogItem(
                id: call.id,
                remoteAddress: call.remoteAddress,
                displayName: call.displayName,
                direction: logDirection,
                date: call.startedAt,
                durationSeconds: duration,
                recordingFileName: currentRecordingFileName ?? savedRecFile
            )
            callLogs.insert(logItem, at: 0)
            if callLogs.count > 120 {
                callLogs = Array(callLogs.prefix(120))
            }
            saveCallLogs()
            callKitProvider?.reportCall(with: call.id, endedAt: Date(), reason: markAsMissed ? .unanswered : .remoteEnded)
        }

        let finalRecordingName = currentRecordingFileName
        currentRecordingFileName = nil
        pendingIncomingSDP = nil
        localAudioLevel = 0
        remoteAudioLevel = 0
        callPhase = .ended(reason)

        if finalRecordingName != nil {
            refreshRecordings()
            showToast("Đã lưu file ghi âm cuộc gọi")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self else { return }
            if case .ended = self.callPhase {
                self.activeCall = nil
                self.callPhase = .idle
                self.callElapsedSeconds = 0
                self.recordingElapsedSeconds = 0
            }
        }
    }

    private func resetInCallFlags() {
        isMuted = false
        isSpeakerOn = false
        isOnHold = false
        isRecordingCall = false
        callElapsedSeconds = 0
        recordingElapsedSeconds = 0
        currentRecordingFileName = nil
        mediaEngine.isMuted = false
        mediaEngine.isOnHold = false
    }

    private func startCallDurationTimer() {
        callTimer?.invalidate()
        callTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.callPhase == .connected else { return }
                self.callElapsedSeconds += 1
                if self.isRecordingCall {
                    self.recordingElapsedSeconds += 1
                }
            }
        }
    }

    // MARK: - Recordings Library & Playback

    func refreshRecordings() {
        let dir = CallRecorderEngine.recordingsDirectory
        Task.detached(priority: .userInitiated) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            let wavFiles = files.filter { ["wav", "m4a", "mp3", "caf"].contains($0.pathExtension.lowercased()) }
            var items: [CallRecordingItem] = []

            for url in wavFiles {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
                let size = Int64(values?.fileSize ?? 0)
                let date = values?.creationDate ?? values?.contentModificationDate ?? Date()
                let asset = AVURLAsset(url: url)
                let durTime = try? await asset.load(.duration)
                let duration = durTime.map { CMTimeGetSeconds($0) } ?? 0

                let name = url.lastPathComponent
                let parsedLabel = Self.extractContactLabel(from: name)
                let isStereo = name.contains("_2ch.")

                items.append(
                    CallRecordingItem(
                        id: url.path,
                        fileName: name,
                        fileURL: url,
                        contactLabel: parsedLabel,
                        date: date,
                        durationSeconds: duration.isFinite ? duration : 0,
                        fileSizeBytes: size,
                        isStereo: isStereo
                    )
                )
            }
            items.sort { $0.date > $1.date }
            await MainActor.run {
                self.recordings = items
            }
        }
    }

    func playOrToggleRecording(_ item: CallRecordingItem) {
        if playingRecordingID == item.id, let player = audioPlayer {
            if player.isPlaying {
                player.pause()
                isPlaybackPlaying = false
            } else {
                configurePlaybackSession()
                player.play()
                isPlaybackPlaying = true
            }
            return
        }

        stopRecordingPlayback()
        configurePlaybackSession()
        do {
            let player = try AVAudioPlayer(contentsOf: item.fileURL)
            player.delegate = self
            player.enableRate = true
            player.rate = playbackRate
            player.prepareToPlay()
            player.play()

            audioPlayer = player
            playingRecordingID = item.id
            playbackDuration = player.duration
            playbackCurrentTime = 0
            isPlaybackPlaying = true

            playbackTimer?.invalidate()
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let p = self.audioPlayer else { return }
                    self.playbackCurrentTime = p.currentTime
                    self.isPlaybackPlaying = p.isPlaying
                }
            }
        } catch {
            showToast("Không phát được file ghi âm: \(error.localizedDescription)")
        }
    }

    func seekPlayback(to seconds: Double) {
        guard let player = audioPlayer else { return }
        let clamped = max(0, min(player.duration, seconds))
        player.currentTime = clamped
        playbackCurrentTime = clamped
    }

    func cyclePlaybackRate() {
        let rates: [Float] = [1.0, 1.25, 1.5, 2.0]
        if let idx = rates.firstIndex(of: playbackRate) {
            playbackRate = rates[(idx + 1) % rates.count]
        } else {
            playbackRate = 1.0
        }
        audioPlayer?.rate = playbackRate
    }

    func stopRecordingPlayback() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        audioPlayer?.stop()
        audioPlayer = nil
        playingRecordingID = nil
        isPlaybackPlaying = false
        playbackCurrentTime = 0
        playbackDuration = 0
    }

    func deleteRecording(_ item: CallRecordingItem) {
        if playingRecordingID == item.id {
            stopRecordingPlayback()
        }
        try? FileManager.default.removeItem(at: item.fileURL)
        refreshRecordings()
    }

    func findRecording(named fileName: String?) -> CallRecordingItem? {
        guard let fileName else { return nil }
        return recordings.first { $0.fileName == fileName }
    }

    private func configurePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            print("Playback session error: \(error.localizedDescription)")
        }
    }

    // MARK: - Contacts

    func checkContactsStatus() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        contactsAuthorized = (status == .authorized)
        if contactsAuthorized {
            loadContacts()
        }
    }

    func requestContactsAccess() {
        let store = CNContactStore()
        store.requestAccess(for: .contacts) { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                self?.contactsAuthorized = granted
                if granted {
                    self?.loadContacts()
                } else {
                    self?.showToast("Bạn có thể bật quyền Danh bạ trong Cài đặt iPhone")
                }
            }
        }
    }

    func loadContacts() {
        Task.detached(priority: .utility) {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            request.sortOrder = .givenName
            var loaded: [PhoneContactItem] = []
            try? store.enumerateContacts(with: request) { contact, _ in
                let phones = contact.phoneNumbers.map { $0.value.stringValue }.filter { !$0.isEmpty }
                guard !phones.isEmpty else { return }
                let full = "\(contact.familyName) \(contact.givenName)".trimmingCharacters(in: .whitespaces)
                loaded.append(
                    PhoneContactItem(
                        id: contact.identifier,
                        fullName: full.isEmpty ? phones[0] : full,
                        phoneNumbers: phones
                    )
                )
            }
            await MainActor.run {
                self.contacts = loaded
            }
        }
    }

    func lookupContactName(for number: String) -> String? {
        let targetDigits = number.filter(\.isNumber)
        guard targetDigits.count >= 4 else { return nil }
        let suffix = String(targetDigits.suffix(8))
        return contacts.first { contact in
            contact.phoneNumbers.contains { phone in
                phone.filter(\.isNumber).hasSuffix(suffix)
            }
        }?.fullName
    }

    // MARK: - Persistence & Helpers

    func clearCallLogs() {
        callLogs.removeAll()
        saveCallLogs()
    }

    private func loadSettings() {
        if let data = UserDefaults.standard.data(forKey: Keys.sipConfig),
           let decoded = try? JSONDecoder().decode(SIPAccountConfig.self, from: data) {
            sipConfig = decoded
        }
        if UserDefaults.standard.object(forKey: Keys.autoRecord) != nil {
            autoRecordEnabled = UserDefaults.standard.bool(forKey: Keys.autoRecord)
        }
        stereoRecordingEnabled = UserDefaults.standard.bool(forKey: Keys.stereoRec)
        if let data = UserDefaults.standard.data(forKey: Keys.callLogs),
           let decoded = try? JSONDecoder().decode([CallLogItem].self, from: data) {
            callLogs = decoded
        }
    }

    private func saveCallLogs() {
        if let data = try? JSONEncoder().encode(callLogs) {
            UserDefaults.standard.set(data, forKey: Keys.callLogs)
        }
    }

    private func requestMicrophonePermission(_ completion: @escaping (Bool) -> Void) {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                completion(granted)
            }
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }

    private nonisolated static func extractContactLabel(from fileName: String) -> String {
        // Call_<Name>_YYYYMMDD_HHMMSS_mix.wav
        let base = (fileName as NSString).deletingPathExtension
        let parts = base.split(separator: "_").map(String.init)
        if parts.count >= 5, parts.first == "Call" {
            return parts[1..<(parts.count - 3)].joined(separator: " ")
        }
        return base
    }
}

// MARK: - SIPClientDelegate

extension VoIPCallManager: SIPClientDelegate {
    nonisolated func sipDidUpdateRegistration(_ state: SIPRegistrationState) {
        Task { @MainActor in
            self.registrationState = state
        }
    }

    nonisolated func sipDidReceiveLog(_ line: String) {
        Task { @MainActor in
            self.sipLogs.insert(line, at: 0)
            if self.sipLogs.count > 40 {
                self.sipLogs = Array(self.sipLogs.prefix(40))
            }
        }
    }

    nonisolated func sipOutgoingCallRinging() {
        Task { @MainActor in
            if self.callPhase == .dialing {
                self.callPhase = .ringing
            }
        }
    }

    nonisolated func sipCallConnected(remoteRTPHost: String, remoteRTPPort: UInt16, codec: AudioCodec) {
        Task { @MainActor in
            guard var call = self.activeCall else { return }
            let wasAlreadyConnected = (self.callPhase == .connected)
            call.codecName = codec.rawValue
            if call.connectedAt == nil {
                call.connectedAt = Date()
            }
            self.activeCall = call
            self.callPhase = .connected

            self.mediaEngine.startMedia(
                remoteHost: remoteRTPHost,
                remotePort: remoteRTPPort,
                codec: codec,
                speakerEnabled: self.isSpeakerOn,
                testEchoMode: false
            )

            if !wasAlreadyConnected {
                self.callKitProvider?.reportOutgoingCall(with: call.id, connectedAt: Date())
                self.startCallDurationTimer()
                if self.autoRecordEnabled {
                    self.startCallRecording()
                }
            }
        }
    }

    nonisolated func sipIncomingCall(
        callID: String,
        callerDisplay: String,
        callerURI: String,
        remoteRTPHost: String,
        remoteRTPPort: UInt16,
        codec: AudioCodec
    ) {
        Task { @MainActor in
            let uuid = UUID()
            let cleanNum = callerURI.replacingOccurrences(of: "sip:", with: "")
                .split(separator: "@").first.map(String.init) ?? callerDisplay
            let resolved = self.lookupContactName(for: cleanNum) ?? callerDisplay

            self.pendingIncomingSDP = (remoteRTPHost, remoteRTPPort, codec)
            self.activeCall = ActiveCallSession(
                id: uuid,
                remoteAddress: cleanNum,
                displayName: resolved,
                direction: .incoming,
                startedAt: Date(),
                connectedAt: nil,
                isTestCall: false,
                codecName: codec.rawValue
            )
            self.resetInCallFlags()
            self.callPhase = .incomingRinging

            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: cleanNum)
            update.localizedCallerName = resolved
            update.hasVideo = false
            self.callKitProvider?.reportNewIncomingCall(with: uuid, update: update) { error in
                if let error {
                    print("CallKit incoming notice: \(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated func sipCallEnded(reason: String) {
        Task { @MainActor in
            let missed = (self.callPhase == .incomingRinging)
            self.finishCall(reason: reason, markAsMissed: missed)
        }
    }
}

// MARK: - CXProviderDelegate

extension VoIPCallManager: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in
            self.finishCall(reason: "Kết thúc", markAsMissed: false)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        action.fulfill()
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        Task { @MainActor in
            self.answerIncomingCall()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        Task { @MainActor in
            self.hangupCall()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        Task { @MainActor in
            self.isMuted = action.isMuted
            self.mediaEngine.isMuted = action.isMuted
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        Task { @MainActor in
            self.isOnHold = action.isOnHold
            self.mediaEngine.isOnHold = action.isOnHold
            action.fulfill()
        }
    }
}

// MARK: - AVAudioPlayerDelegate

extension VoIPCallManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.stopRecordingPlayback()
        }
    }
}
