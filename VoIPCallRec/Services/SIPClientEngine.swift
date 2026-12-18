import CryptoKit
import Foundation

protocol SIPClientDelegate: AnyObject {
    func sipDidUpdateRegistration(_ state: SIPRegistrationState)
    func sipDidReceiveLog(_ line: String)
    func sipOutgoingCallRinging()
    func sipCallConnected(remoteRTPHost: String, remoteRTPPort: UInt16, codec: AudioCodec)
    func sipIncomingCall(callID: String, callerDisplay: String, callerURI: String, remoteRTPHost: String, remoteRTPPort: UInt16, codec: AudioCodec)
    func sipCallEnded(reason: String)
}

/// Client SIP chuẩn RFC 3261 + Digest Auth (RFC 2617) + SDP (RFC 4566) thuần Swift.
/// Tương thích Asterisk, FreePBX, 3CX, FreeSWITCH, Linphone.org, Zadarma, Telnyx, SIP Trunk VN...
final class SIPClientEngine {
    weak var delegate: SIPClientDelegate?

    private let socket = UDPSocket(label: "com.voipcallrec.sip.udp")
    private var account: SIPAccountConfig = SIPAccountConfig()

    private var localIP: String = "127.0.0.1"
    private var advertisedIP: String = "127.0.0.1"
    private var advertisedPort: UInt16 = 5060

    private var regCallID: String = UUID().uuidString
    private var regFromTag: String = SIPClientEngine.randomTag()
    private var regCSeq: Int = 1
    private var regTimer: Timer?
    private var keepAliveTimer: Timer?
    private var regAuthRetries: Int = 0

    // Trạng thái cuộc gọi SIP hiện tại
    private struct ActiveDialog {
        var callID: String
        var localTag: String
        var remoteTag: String
        var remoteURI: String
        var remoteContact: String
        var cseq: Int
        var isOutgoing: Bool
        var localRTPPort: UInt16
        var branch: String
        var lastInviteHeaderVia: String
        var lastInviteFrom: String
        var lastInviteTo: String
        var lastInviteCSeq: String
        var isConnected: Bool
        var inviteAuthRetries: Int
    }

    private var dialog: ActiveDialog?
    private var isRegistered: Bool = false

    init() {
        socket.onReceive = { [weak self] data, ip, port in
            self?.handleIncomingPacket(data, fromIP: ip, fromPort: port)
        }
    }

    deinit {
        disconnect()
    }

    func register(account: SIPAccountConfig) {
        disconnect()
        self.account = account
        guard account.isConfigured else {
            notifyReg(.unconfigured)
            return
        }

        localIP = UDPSocket.localIPv4Address()
        advertisedIP = localIP

        guard socket.bind(port: 0) else {
            notifyReg(.failed("Không mở được cổng mạng UDP"))
            return
        }
        advertisedPort = socket.localPort
        regCallID = "\(UUID().uuidString)@\(localIP)"
        regFromTag = Self.randomTag()
        regCSeq = 1
        regAuthRetries = 0

        notifyReg(.registering)
        log("REGISTER -> \(account.username)@\(account.server):\(account.port) (local \(localIP):\(socket.localPort))")
        sendRegister(authHeader: nil, expires: 180)

        DispatchQueue.main.async { [weak self] in
            self?.regTimer?.invalidate()
            self?.regTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
                guard let self, self.account.isConfigured else { return }
                self.regAuthRetries = 0
                self.sendRegister(authHeader: nil, expires: 180)
            }
            self?.keepAliveTimer?.invalidate()
            self?.keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
                guard let self, self.account.isConfigured else { return }
                self.socket.send(data: Data("\r\n\r\n".utf8), toHost: self.account.server, port: UInt16(self.account.port))
            }
        }
    }

    func disconnect() {
        DispatchQueue.main.async { [weak self] in
            self?.regTimer?.invalidate()
            self?.regTimer = nil
            self?.keepAliveTimer?.invalidate()
            self?.keepAliveTimer = nil
        }
        if isRegistered && account.isConfigured {
            sendRegister(authHeader: nil, expires: 0)
        }
        isRegistered = false
        dialog = nil
        socket.close()
        notifyReg(account.isConfigured ? .disconnected : .unconfigured)
    }

    func startOutgoingCall(target: String, localRTPPort: UInt16) {
        guard account.isConfigured else {
            delegate?.sipCallEnded(reason: "Chưa cấu hình tài khoản SIP")
            return
        }
        if socket.localPort == 0 {
            localIP = UDPSocket.localIPv4Address()
            advertisedIP = localIP
            guard socket.bind(port: 0) else {
                delegate?.sipCallEnded(reason: "Lỗi mở cổng UDP SIP")
                return
            }
            advertisedPort = socket.localPort
        }

        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURI: String
        if cleanTarget.lowercased().hasPrefix("sip:") {
            targetURI = cleanTarget
        } else if cleanTarget.contains("@") {
            targetURI = "sip:\(cleanTarget)"
        } else {
            targetURI = "sip:\(cleanTarget)@\(account.server)"
        }

        let callID = "\(UUID().uuidString)@\(localIP)"
        let localTag = Self.randomTag()
        let branch = "z9hG4bK-\(Self.randomTag())"

        let d = ActiveDialog(
            callID: callID,
            localTag: localTag,
            remoteTag: "",
            remoteURI: targetURI,
            remoteContact: targetURI,
            cseq: 1,
            isOutgoing: true,
            localRTPPort: localRTPPort,
            branch: branch,
            lastInviteHeaderVia: "",
            lastInviteFrom: "",
            lastInviteTo: "",
            lastInviteCSeq: "",
            isConnected: false,
            inviteAuthRetries: 0
        )
        dialog = d
        log("INVITE -> \(targetURI) (RTP local port \(localRTPPort))")
        sendInvite(dialog: d, authHeader: nil)
    }

    func answerIncomingCall(localRTPPort: UInt16) {
        guard var d = dialog, !d.isOutgoing else { return }
        d.localRTPPort = localRTPPort
        d.isConnected = true
        dialog = d

        let sdp = buildSDP(rtpPort: localRTPPort)
        let toHeader = d.lastInviteTo.contains("tag=") ? d.lastInviteTo : "\(d.lastInviteTo);tag=\(d.localTag)"
        let response = [
            "SIP/2.0 200 OK",
            "Via: \(d.lastInviteHeaderVia)",
            "From: \(d.lastInviteFrom)",
            "To: \(toHeader)",
            "Call-ID: \(d.callID)",
            "CSeq: \(d.lastInviteCSeq)",
            "Contact: <sip:\(account.username)@\(advertisedIP):\(advertisedPort)>",
            "Content-Type: application/sdp",
            "Content-Length: \(sdp.utf8.count)",
            "",
            sdp
        ].joined(separator: "\r\n")

        log("200 OK -> Trả lời cuộc gọi đến \(d.remoteURI)")
        sendRaw(response)
    }

    func declineIncomingCall() {
        guard let d = dialog, !d.isOutgoing else { return }
        let toHeader = d.lastInviteTo.contains("tag=") ? d.lastInviteTo : "\(d.lastInviteTo);tag=\(d.localTag)"
        let response = [
            "SIP/2.0 486 Busy Here",
            "Via: \(d.lastInviteHeaderVia)",
            "From: \(d.lastInviteFrom)",
            "To: \(toHeader)",
            "Call-ID: \(d.callID)",
            "CSeq: \(d.lastInviteCSeq)",
            "Content-Length: 0",
            "",
            ""
        ].joined(separator: "\r\n")
        log("486 Busy Here -> Từ chối cuộc gọi đến")
        sendRaw(response)
        dialog = nil
    }

    func hangupCurrentCall() {
        guard var d = dialog else { return }
        if d.isOutgoing && !d.isConnected {
            // Hủy cuộc gọi đang đổ chuông bằng CANCEL
            let cancelReq = [
                "CANCEL \(d.remoteURI) SIP/2.0",
                "Via: SIP/2.0/UDP \(advertisedIP):\(advertisedPort);rport;branch=\(d.branch)",
                "Max-Forwards: 70",
                "From: \"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>;tag=\(d.localTag)",
                "To: <\(d.remoteURI)>",
                "Call-ID: \(d.callID)",
                "CSeq: \(d.cseq) CANCEL",
                "User-Agent: VoIPCallRec-iOS/1.0",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            log("CANCEL -> Hủy cuộc gọi đi")
            sendRaw(cancelReq)
        } else {
            d.cseq += 1
            let branch = "z9hG4bK-\(Self.randomTag())"
            let fromHeader: String
            let toHeader: String
            if d.isOutgoing {
                fromHeader = "\"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>;tag=\(d.localTag)"
                toHeader = d.remoteTag.isEmpty ? "<\(d.remoteURI)>" : "<\(d.remoteURI)>;tag=\(d.remoteTag)"
            } else {
                fromHeader = "<sip:\(account.username)@\(account.server)>;tag=\(d.localTag)"
                toHeader = d.remoteTag.isEmpty ? "<\(d.remoteURI)>" : "<\(d.remoteURI)>;tag=\(d.remoteTag)"
            }
            let target = d.remoteContact.isEmpty ? d.remoteURI : d.remoteContact
            let byeReq = [
                "BYE \(target) SIP/2.0",
                "Via: SIP/2.0/UDP \(advertisedIP):\(advertisedPort);rport;branch=\(branch)",
                "Max-Forwards: 70",
                "From: \(fromHeader)",
                "To: \(toHeader)",
                "Call-ID: \(d.callID)",
                "CSeq: \(d.cseq) BYE",
                "User-Agent: VoIPCallRec-iOS/1.0",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            log("BYE -> Kết thúc cuộc gọi")
            sendRaw(byeReq)
        }
        dialog = nil
    }

    // MARK: - SIP Builders

    private func sendRegister(authHeader: String?, expires: Int) {
        regCSeq += 1
        let branch = "z9hG4bK-\(Self.randomTag())"
        let requestURI = "sip:\(account.server)"
        var lines = [
            "REGISTER \(requestURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(advertisedIP):\(advertisedPort);rport;branch=\(branch)",
            "Max-Forwards: 70",
            "From: \"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>;tag=\(regFromTag)",
            "To: \"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>",
            "Call-ID: \(regCallID)",
            "CSeq: \(regCSeq) REGISTER",
            "Contact: <sip:\(account.username)@\(advertisedIP):\(advertisedPort);transport=udp>",
            "Expires: \(expires)",
            "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS",
            "User-Agent: VoIPCallRec-iOS/1.0"
        ]
        if let authHeader {
            lines.append(authHeader)
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        sendRaw(lines.joined(separator: "\r\n"))
    }

    private func sendInvite(dialog d: ActiveDialog, authHeader: String?) {
        let sdp = buildSDP(rtpPort: d.localRTPPort)
        var lines = [
            "INVITE \(d.remoteURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(advertisedIP):\(advertisedPort);rport;branch=\(d.branch)",
            "Max-Forwards: 70",
            "From: \"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>;tag=\(d.localTag)",
            "To: <\(d.remoteURI)>",
            "Call-ID: \(d.callID)",
            "CSeq: \(d.cseq) INVITE",
            "Contact: <sip:\(account.username)@\(advertisedIP):\(advertisedPort);transport=udp>",
            "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS",
            "User-Agent: VoIPCallRec-iOS/1.0"
        ]
        if let authHeader {
            lines.append(authHeader)
        }
        lines.append("Content-Type: application/sdp")
        lines.append("Content-Length: \(sdp.utf8.count)")
        lines.append("")
        lines.append(sdp)
        sendRaw(lines.joined(separator: "\r\n"))
    }

    private func sendAck(dialog d: ActiveDialog, toHeader: String, cseqNum: Int) {
        let branch = "z9hG4bK-\(Self.randomTag())"
        let target = d.remoteContact.isEmpty ? d.remoteURI : d.remoteContact
        let ack = [
            "ACK \(target) SIP/2.0",
            "Via: SIP/2.0/UDP \(advertisedIP):\(advertisedPort);rport;branch=\(branch)",
            "Max-Forwards: 70",
            "From: \"\(account.effectiveDisplayName)\" <sip:\(account.username)@\(account.server)>;tag=\(d.localTag)",
            "To: \(toHeader)",
            "Call-ID: \(d.callID)",
            "CSeq: \(cseqNum) ACK",
            "User-Agent: VoIPCallRec-iOS/1.0",
            "Content-Length: 0",
            "",
            ""
        ].joined(separator: "\r\n")
        sendRaw(ack)
    }

    private func buildSDP(rtpPort: UInt16) -> String {
        let sessionID = Int(Date().timeIntervalSince1970)
        let payloadOrder = (account.preferredCodec == .pcma) ? "8 0 101" : "0 8 101"
        return [
            "v=0",
            "o=\(account.username) \(sessionID) \(sessionID) IN IP4 \(advertisedIP)",
            "s=VoIPCallRec",
            "c=IN IP4 \(advertisedIP)",
            "t=0 0",
            "m=audio \(rtpPort) RTP/AVP \(payloadOrder)",
            "a=rtpmap:0 PCMU/8000",
            "a=rtpmap:8 PCMA/8000",
            "a=rtpmap:101 telephone-event/8000",
            "a=fmtp:101 0-16",
            "a=ptime:20",
            "a=sendrecv",
            ""
        ].joined(separator: "\r\n")
    }

    private func sendRaw(_ text: String) {
        guard account.isConfigured else { return }
        socket.send(data: Data(text.utf8), toHost: account.server, port: UInt16(account.port))
    }

    // MARK: - Incoming SIP Parser

    private func handleIncomingPacket(_ data: Data, fromIP: String, fromPort: UInt16) {
        guard let raw = String(data: data, encoding: .utf8) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let parts = raw.components(separatedBy: "\r\n\r\n")
        let headerPart = parts.first ?? raw
        let bodyPart = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
        let lines = headerPart.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        guard let startLine = lines.first else { return }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if headers[key] == nil {
                    headers[key] = val
                }
            }
        }

        // Cập nhật IP/Port NAT từ Via received/rport nếu server trả về
        if let via = headers["via"] {
            if let received = extractParam("received", from: via), !received.isEmpty {
                advertisedIP = received
            }
            if let rportStr = extractParam("rport", from: via), let rport = UInt16(rportStr), rport > 0 {
                advertisedPort = rport
            }
        }

        if startLine.hasPrefix("SIP/2.0") {
            handleResponse(startLine: startLine, headers: headers, body: bodyPart)
        } else {
            handleRequest(startLine: startLine, headers: headers, body: bodyPart)
        }
    }

    private func handleResponse(startLine: String, headers: [String: String], body: String) {
        let tokens = startLine.split(separator: " ", maxSplits: 2)
        guard tokens.count >= 2, let statusCode = Int(tokens[1]) else { return }
        let reasonPhrase = tokens.count >= 3 ? String(tokens[2]) : ""
        let cseq = headers["cseq"] ?? ""
        let method = cseq.split(separator: " ").last.map(String.init) ?? ""
        let cseqNum = Int(cseq.split(separator: " ").first ?? "1") ?? 1

        log("<- SIP \(statusCode) \(reasonPhrase) [\(method)]")

        if method == "REGISTER" {
            switch statusCode {
            case 200:
                isRegistered = true
                regAuthRetries = 0
                notifyReg(.registered(account.shortIdentity))
            case 401, 407:
                guard regAuthRetries < 2 else {
                    notifyReg(.failed("Sai mật khẩu hoặc tài khoản SIP (\(statusCode))"))
                    return
                }
                regAuthRetries += 1
                let challenge = headers[statusCode == 401 ? "www-authenticate" : "proxy-authenticate"] ?? ""
                let authHeaderName = (statusCode == 401) ? "Authorization" : "Proxy-Authorization"
                if let authLine = buildDigestAuthHeader(
                    headerName: authHeaderName,
                    challenge: challenge,
                    method: "REGISTER",
                    uri: "sip:\(account.server)"
                ) {
                    sendRegister(authHeader: authLine, expires: 180)
                } else {
                    notifyReg(.failed("Không phân tích được xác thực SIP Digest"))
                }
            case 400...699:
                isRegistered = false
                notifyReg(.failed("\(statusCode) \(reasonPhrase)"))
            default:
                break
            }
            return
        }

        if method == "INVITE" {
            guard var d = dialog else { return }
            let toHeader = headers["to"] ?? "<\(d.remoteURI)>"
            if let remoteTag = extractParam("tag", from: toHeader) {
                d.remoteTag = remoteTag
            }
            if let contact = headers["contact"], let uri = extractAngleURI(contact) {
                d.remoteContact = uri
            }
            dialog = d

            switch statusCode {
            case 100:
                break
            case 180, 183:
                delegate?.sipOutgoingCallRinging()
                if statusCode == 183, let sdp = parseSDP(body) {
                    delegate?.sipCallConnected(remoteRTPHost: sdp.ip, remoteRTPPort: sdp.port, codec: sdp.codec)
                }
            case 200:
                d.isConnected = true
                dialog = d
                sendAck(dialog: d, toHeader: toHeader, cseqNum: cseqNum)
                if let sdp = parseSDP(body) {
                    log("RTP kết nối -> \(sdp.ip):\(sdp.port) (\(sdp.codec.rawValue))")
                    delegate?.sipCallConnected(remoteRTPHost: sdp.ip, remoteRTPPort: sdp.port, codec: sdp.codec)
                } else {
                    delegate?.sipCallConnected(remoteRTPHost: account.server, remoteRTPPort: 0, codec: account.preferredCodec)
                }
            case 401, 407:
                sendAck(dialog: d, toHeader: toHeader, cseqNum: cseqNum)
                guard d.inviteAuthRetries < 2 else {
                    dialog = nil
                    delegate?.sipCallEnded(reason: "Xác thực SIP thất bại (\(statusCode))")
                    return
                }
                d.inviteAuthRetries += 1
                d.cseq += 1
                d.branch = "z9hG4bK-\(Self.randomTag())"
                dialog = d
                let challenge = headers[statusCode == 401 ? "www-authenticate" : "proxy-authenticate"] ?? ""
                let authHeaderName = (statusCode == 401) ? "Authorization" : "Proxy-Authorization"
                if let authLine = buildDigestAuthHeader(
                    headerName: authHeaderName,
                    challenge: challenge,
                    method: "INVITE",
                    uri: d.remoteURI
                ) {
                    sendInvite(dialog: d, authHeader: authLine)
                } else {
                    dialog = nil
                    delegate?.sipCallEnded(reason: "Lỗi xác thực cuộc gọi SIP")
                }
            case 400...699:
                sendAck(dialog: d, toHeader: toHeader, cseqNum: cseqNum)
                dialog = nil
                delegate?.sipCallEnded(reason: friendlySIPError(code: statusCode, fallback: reasonPhrase))
            default:
                break
            }
        }
    }

    private func handleRequest(startLine: String, headers: [String: String], body: String) {
        let method = startLine.split(separator: " ").first.map(String.init) ?? ""
        let via = headers["via"] ?? ""
        let from = headers["from"] ?? ""
        let to = headers["to"] ?? ""
        let callID = headers["call-id"] ?? ""
        let cseq = headers["cseq"] ?? ""

        log("<- SIP REQ \(method)")

        switch method {
        case "OPTIONS":
            let resp = [
                "SIP/2.0 200 OK",
                "Via: \(via)",
                "From: \(from)",
                "To: \(to);tag=\(Self.randomTag())",
                "Call-ID: \(callID)",
                "CSeq: \(cseq)",
                "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            sendRaw(resp)

        case "INVITE":
            if dialog != nil {
                // Đang bận cuộc gọi khác
                let busy = [
                    "SIP/2.0 486 Busy Here",
                    "Via: \(via)",
                    "From: \(from)",
                    "To: \(to);tag=\(Self.randomTag())",
                    "Call-ID: \(callID)",
                    "CSeq: \(cseq)",
                    "Content-Length: 0",
                    "",
                    ""
                ].joined(separator: "\r\n")
                sendRaw(busy)
                return
            }

            let localTag = Self.randomTag()
            let remoteTag = extractParam("tag", from: from) ?? ""
            let callerURI = extractAngleURI(from) ?? from
            let callerDisplay = extractDisplayName(from) ?? callerURI.replacingOccurrences(of: "sip:", with: "")
            let contactURI = extractAngleURI(headers["contact"] ?? "") ?? callerURI

            dialog = ActiveDialog(
                callID: callID,
                localTag: localTag,
                remoteTag: remoteTag,
                remoteURI: callerURI,
                remoteContact: contactURI,
                cseq: 1,
                isOutgoing: false,
                localRTPPort: 0,
                branch: "z9hG4bK-\(Self.randomTag())",
                lastInviteHeaderVia: via,
                lastInviteFrom: from,
                lastInviteTo: to,
                lastInviteCSeq: cseq,
                isConnected: false,
                inviteAuthRetries: 0
            )

            // Gửi 100 Trying & 180 Ringing
            let ringing = [
                "SIP/2.0 180 Ringing",
                "Via: \(via)",
                "From: \(from)",
                "To: \(to);tag=\(localTag)",
                "Call-ID: \(callID)",
                "CSeq: \(cseq)",
                "Contact: <sip:\(account.username)@\(advertisedIP):\(advertisedPort)>",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            sendRaw(ringing)

            let sdp = parseSDP(body) ?? (ip: account.server, port: 0, codec: account.preferredCodec)
            delegate?.sipIncomingCall(
                callID: callID,
                callerDisplay: callerDisplay,
                callerURI: callerURI,
                remoteRTPHost: sdp.ip,
                remoteRTPPort: sdp.port,
                codec: sdp.codec
            )

        case "BYE":
            let ok = [
                "SIP/2.0 200 OK",
                "Via: \(via)",
                "From: \(from)",
                "To: \(to)",
                "Call-ID: \(callID)",
                "CSeq: \(cseq)",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            sendRaw(ok)
            if dialog?.callID == callID {
                dialog = nil
                delegate?.sipCallEnded(reason: "Đầu dây bên kia đã kết thúc")
            }

        case "CANCEL":
            let ok = [
                "SIP/2.0 200 OK",
                "Via: \(via)",
                "From: \(from)",
                "To: \(to)",
                "Call-ID: \(callID)",
                "CSeq: \(cseq)",
                "Content-Length: 0",
                "",
                ""
            ].joined(separator: "\r\n")
            sendRaw(ok)
            if let d = dialog, d.callID == callID {
                let term = [
                    "SIP/2.0 487 Request Terminated",
                    "Via: \(d.lastInviteHeaderVia)",
                    "From: \(d.lastInviteFrom)",
                    "To: \(d.lastInviteTo);tag=\(d.localTag)",
                    "Call-ID: \(d.callID)",
                    "CSeq: \(d.lastInviteCSeq)",
                    "Content-Length: 0",
                    "",
                    ""
                ].joined(separator: "\r\n")
                sendRaw(term)
                dialog = nil
                delegate?.sipCallEnded(reason: "Cuộc gọi nhỡ")
            }

        default:
            break
        }
    }

    // MARK: - Digest Auth & SDP Parsing

    private func buildDigestAuthHeader(
        headerName: String,
        challenge: String,
        method: String,
        uri: String
    ) -> String? {
        guard let realm = extractQuotedOrBare("realm", from: challenge),
              let nonce = extractQuotedOrBare("nonce", from: challenge) else {
            return nil
        }
        let qopRaw = extractQuotedOrBare("qop", from: challenge)
        let opaque = extractQuotedOrBare("opaque", from: challenge)
        let user = account.effectiveAuthUser
        let pass = account.password

        let ha1 = md5Hex("\(user):\(realm):\(pass)")
        let ha2 = md5Hex("\(method):\(uri)")

        let responseHash: String
        var parts = [
            "username=\"\(user)\"",
            "realm=\"\(realm)\"",
            "nonce=\"\(nonce)\"",
            "uri=\"\(uri)\""
        ]

        if let qopRaw, qopRaw.contains("auth") {
            let nc = "00000001"
            let cnonce = Self.randomTag()
            responseHash = md5Hex("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)")
            parts.append("qop=auth")
            parts.append("nc=\(nc)")
            parts.append("cnonce=\"\(cnonce)\"")
        } else {
            responseHash = md5Hex("\(ha1):\(nonce):\(ha2)")
        }

        parts.append("response=\"\(responseHash)\"")
        parts.append("algorithm=MD5")
        if let opaque {
            parts.append("opaque=\"\(opaque)\"")
        }
        return "\(headerName): Digest " + parts.joined(separator: ", ")
    }

    private func parseSDP(_ sdp: String) -> (ip: String, port: UInt16, codec: AudioCodec)? {
        var ip: String?
        var port: UInt16?
        var codec: AudioCodec = account.preferredCodec

        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("c=IN IP4 ") {
                let addrPart = line.replacingOccurrences(of: "c=IN IP4 ", with: "")
                ip = addrPart.split(separator: "/").first.map(String.init)
            } else if line.hasPrefix("m=audio ") {
                let comps = line.split(separator: " ")
                if comps.count >= 4, let p = UInt16(comps[1]) {
                    port = p
                    let formats = comps.dropFirst(3).map(String.init)
                    if let first = formats.first {
                        if first == "8" {
                            codec = .pcma
                        } else if first == "0" {
                            codec = .pcmu
                        } else if formats.contains("0") {
                            codec = .pcmu
                        } else if formats.contains("8") {
                            codec = .pcma
                        }
                    }
                }
            }
        }
        guard let finalIP = ip, let finalPort = port else { return nil }
        return (finalIP, finalPort, codec)
    }

    private func md5Hex(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func extractQuotedOrBare(_ key: String, from text: String) -> String? {
        let pattern = "\(key)=(\"([^\"]+)\"|([^,\\s]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if match.range(at: 2).location != NSNotFound {
            return ns.substring(with: match.range(at: 2))
        }
        if match.range(at: 3).location != NSNotFound {
            return ns.substring(with: match.range(at: 3))
        }
        return nil
    }

    private func extractParam(_ key: String, from header: String) -> String? {
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("\(key.lowercased())=") {
                return String(trimmed.dropFirst(key.count + 1))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            }
        }
        return nil
    }

    private func extractAngleURI(_ header: String) -> String? {
        if let start = header.firstIndex(of: "<"), let end = header.firstIndex(of: ">"), start < end {
            return String(header[header.index(after: start)..<end])
        }
        return nil
    }

    private func extractDisplayName(_ fromHeader: String) -> String? {
        if let firstQuote = fromHeader.firstIndex(of: "\"") {
            let rest = fromHeader[fromHeader.index(after: firstQuote)...]
            if let secondQuote = rest.firstIndex(of: "\"") {
                let name = String(rest[..<secondQuote]).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { return name }
            }
        }
        if let uri = extractAngleURI(fromHeader) {
            let cleaned = uri.replacingOccurrences(of: "sip:", with: "")
            return cleaned.split(separator: "@").first.map(String.init)
        }
        return nil
    }

    private func friendlySIPError(code: Int, fallback: String) -> String {
        switch code {
        case 401, 403: return "Tài khoản SIP bị từ chối (\(code))"
        case 404: return "Không tìm thấy số gọi (\(code))"
        case 408: return "Hết thời gian chờ kết nối"
        case 480: return "Thuê bao tạm thời không liên lạc được"
        case 486: return "Đầu dây bên kia đang bận"
        case 487: return "Cuộc gọi đã hủy"
        case 503: return "Tổng đài SIP tạm quá tải"
        case 603: return "Cuộc gọi bị từ chối"
        default: return "Kết thúc (\(code) \(fallback))"
        }
    }

    private func notifyReg(_ state: SIPRegistrationState) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.sipDidUpdateRegistration(state)
        }
    }

    private func log(_ line: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let stamped = "[\(fmt.string(from: Date()))] \(line)"
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.sipDidReceiveLog(stamped)
        }
    }

    private static func randomTag() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
    }
}
