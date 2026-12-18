import Foundation

enum AudioCodec: String, Codable, CaseIterable, Identifiable {
    case pcmu = "PCMU"
    case pcma = "PCMA"

    var id: String { rawValue }

    var payloadType: UInt8 {
        switch self {
        case .pcmu: return 0
        case .pcma: return 8
        }
    }

    var displayName: String {
        switch self {
        case .pcmu: return "G.711 µ-law (PCMU)"
        case .pcma: return "G.711 A-law (PCMA)"
        }
    }
}

struct SIPAccountConfig: Codable, Equatable {
    var server: String = ""
    var port: Int = 5060
    var username: String = ""
    var password: String = ""
    var displayName: String = ""
    var authUsername: String = ""
    var preferredCodec: AudioCodec = .pcmu

    var isConfigured: Bool {
        !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveAuthUser: String {
        let trimmed = authUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? username.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    var effectiveDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? username.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    var shortIdentity: String {
        "\(username)@\(server)"
    }
}

enum SIPRegistrationState: Equatable {
    case unconfigured
    case disconnected
    case registering
    case registered(String)
    case failed(String)

    var isRegistered: Bool {
        if case .registered = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .unconfigured: return "Chưa cấu hình SIP"
        case .disconnected: return "Đã ngắt kết nối SIP"
        case .registering: return "Đang đăng ký SIP..."
        case .registered(let id): return "SIP Sẵn sàng • \(id)"
        case .failed(let msg): return "Lỗi SIP: \(msg)"
        }
    }
}

enum CallDirection: String, Codable {
    case outgoing
    case incoming
    case missed
    case testEcho

    var label: String {
        switch self {
        case .outgoing: return "Cuộc gọi đi"
        case .incoming: return "Cuộc gọi đến"
        case .missed: return "Cuộc gọi nhỡ"
        case .testEcho: return "Gọi thử Echo"
        }
    }

    var iconName: String {
        switch self {
        case .outgoing: return "phone.arrow.up.right.fill"
        case .incoming: return "phone.arrow.down.left.fill"
        case .missed: return "phone.down.fill"
        case .testEcho: return "waveform.circle.fill"
        }
    }
}

enum CallPhase: Equatable {
    case idle
    case dialing
    case ringing
    case incomingRinging
    case connected
    case ended(String)

    var isActive: Bool {
        switch self {
        case .dialing, .ringing, .incomingRinging, .connected:
            return true
        case .idle, .ended:
            return false
        }
    }

    var statusText: String {
        switch self {
        case .idle: return ""
        case .dialing: return "Đang kết nối..."
        case .ringing: return "Đang đổ chuông..."
        case .incomingRinging: return "Cuộc gọi VoIP đến..."
        case .connected: return "Đang đàm thoại"
        case .ended(let reason): return reason
        }
    }
}

struct ActiveCallSession: Equatable {
    let id: UUID
    let remoteAddress: String
    let displayName: String
    let direction: CallDirection
    let startedAt: Date
    var connectedAt: Date?
    var isTestCall: Bool
    var codecName: String
}

struct CallLogItem: Identifiable, Codable, Equatable {
    let id: UUID
    let remoteAddress: String
    let displayName: String
    let direction: CallDirection
    let date: Date
    let durationSeconds: TimeInterval
    let recordingFileName: String?
}

struct CallRecordingItem: Identifiable, Hashable {
    let id: String
    let fileName: String
    let fileURL: URL
    let contactLabel: String
    let date: Date
    let durationSeconds: Double
    let fileSizeBytes: Int64
    let isStereo: Bool
}

struct PhoneContactItem: Identifiable, Hashable {
    let id: String
    let fullName: String
    let phoneNumbers: [String]
}

enum CallFormatters {
    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatFileSize(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt.string(fromByteCount: bytes)
    }

    static func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "vi_VN")
        fmt.dateFormat = "HH:mm • dd/MM/yyyy"
        return fmt.string(from: date)
    }

    static func sanitizeFileComponent(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+-_"))
        let cleaned = text.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return result.isEmpty ? "Unknown" : String(result.prefix(32))
    }

    static func normalizePhoneNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") {
            return trimmed
        }
        let valid = CharacterSet(charactersIn: "0123456789+*#")
        return String(trimmed.unicodeScalars.filter { valid.contains($0) })
    }
}
