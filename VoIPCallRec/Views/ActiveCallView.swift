import SwiftUI

struct ActiveCallView: View {
    @ObservedObject var manager: VoIPCallManager
    @State private var showInCallKeypad: Bool = false
    @State private var dtmfEntered: String = ""
    @State private var pulseRec: Bool = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.09, blue: 0.15),
                    Color(red: 0.03, green: 0.05, blue: 0.08)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 18) {
                // Thông tin cuộc gọi & trạng thái ghi âm
                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(Color(red: 0.10, green: 0.80, blue: 0.52).opacity(0.18))
                            .frame(width: 96, height: 96)
                        Image(systemName: manager.activeCall?.isTestCall == true ? "waveform.circle.fill" : "person.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(.top, 26)

                    Text(manager.activeCall?.displayName ?? "Cuộc gọi VoIP")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 20)

                    Text(manager.activeCall?.remoteAddress ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))

                    HStack(spacing: 8) {
                        Text(callStatusDisplay)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(manager.callPhase == .connected ? Color(red: 0.15, green: 0.85, blue: 0.56) : .white.opacity(0.85))

                        if let codec = manager.activeCall?.codecName, !codec.isEmpty {
                            Text(codec)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.10))
                                .clipShape(Capsule())
                        }
                    }

                    // Huy hiệu trạng thái ghi âm 2 chiều + thanh mức âm thanh trực tiếp
                    if manager.callPhase == .connected {
                        recordingStatusBanner
                            .padding(.top, 6)
                    }
                }

                Spacer()

                if manager.callPhase == .incomingRinging {
                    incomingActionRow
                } else {
                    if showInCallKeypad {
                        inCallDTMFKeypad
                    } else {
                        inCallControlsGrid
                    }

                    // Nút kết thúc cuộc gọi
                    Button {
                        manager.hangupCall()
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 76, height: 76)
                            .background(Color(red: 0.94, green: 0.22, blue: 0.28))
                            .clipShape(Circle())
                            .shadow(color: Color.red.opacity(0.45), radius: 14, y: 5)
                    }
                    .padding(.top, 8)
                }

                Spacer(minLength: 24)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulseRec = true
            }
        }
    }

    private var callStatusDisplay: String {
        if manager.isOnHold {
            return "Đang giữ máy • \(CallFormatters.formatDuration(Double(manager.callElapsedSeconds)))"
        }
        if manager.callPhase == .connected {
            return CallFormatters.formatDuration(Double(manager.callElapsedSeconds))
        }
        return manager.callPhase.statusText
    }

    private var recordingStatusBanner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(manager.isRecordingCall ? Color.red : Color.gray)
                    .frame(width: 10, height: 10)
                    .opacity(manager.isRecordingCall ? (pulseRec ? 1.0 : 0.35) : 0.6)

                if manager.isRecordingCall {
                    Text("ĐANG GHI ÂM 2 CHIỀU • \(CallFormatters.formatDuration(Double(manager.recordingElapsedSeconds)))")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                } else {
                    Text("Ghi âm đang tắt — Bấm nút Ghi âm bên dưới")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(manager.isRecordingCall ? Color.red.opacity(0.24) : Color.white.opacity(0.08))
            .overlay(
                Capsule().stroke(
                    manager.isRecordingCall ? Color.red.opacity(0.65) : Color.white.opacity(0.14),
                    lineWidth: 1
                )
            )
            .clipShape(Capsule())

            // Thanh tín hiệu 2 chiều (Micro TX & Đầu dây kia RX)
            HStack(spacing: 16) {
                audioMeterBar(label: "Micro", level: manager.localAudioLevel, color: Color(red: 0.14, green: 0.84, blue: 0.56))
                audioMeterBar(label: "Đầu dây kia", level: manager.remoteAudioLevel, color: Color(red: 0.25, green: 0.65, blue: 0.98))
            }
            .padding(.horizontal, 36)
        }
    }

    private func audioMeterBar(label: String, level: Float, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(color)
                        .frame(width: max(4, geo.size.width * CGFloat(level)))
                        .animation(.linear(duration: 0.08), value: level)
                }
            }
            .frame(height: 6)
        }
    }

    private var inCallControlsGrid: some View {
        VStack(spacing: 20) {
            HStack(spacing: 26) {
                callActionCircle(
                    icon: manager.isMuted ? "mic.slash.fill" : "mic.fill",
                    title: manager.isMuted ? "Đã tắt mic" : "Tắt tiếng",
                    active: manager.isMuted,
                    activeColor: .white,
                    activeIconColor: .black
                ) {
                    manager.toggleMute()
                }

                callActionCircle(
                    icon: "circle.grid.3x3.fill",
                    title: "Bàn phím",
                    active: showInCallKeypad,
                    activeColor: .white,
                    activeIconColor: .black
                ) {
                    showInCallKeypad = true
                }

                callActionCircle(
                    icon: manager.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                    title: "Loa ngoài",
                    active: manager.isSpeakerOn,
                    activeColor: .white,
                    activeIconColor: .black
                ) {
                    manager.toggleSpeaker()
                }
            }

            HStack(spacing: 26) {
                callActionCircle(
                    icon: manager.isRecordingCall ? "stop.circle.fill" : "record.circle",
                    title: manager.isRecordingCall ? "Dừng ghi" : "Ghi âm",
                    active: manager.isRecordingCall,
                    activeColor: Color(red: 0.94, green: 0.22, blue: 0.28),
                    activeIconColor: .white
                ) {
                    manager.toggleCallRecording()
                }

                callActionCircle(
                    icon: manager.isOnHold ? "play.fill" : "pause.fill",
                    title: manager.isOnHold ? "Tiếp tục" : "Giữ máy",
                    active: manager.isOnHold,
                    activeColor: .orange,
                    activeIconColor: .white
                ) {
                    manager.toggleHold()
                }

                callActionCircle(
                    icon: manager.autoRecordEnabled ? "checkmark.circle.fill" : "circle.dashed",
                    title: manager.autoRecordEnabled ? "Tự ghi: BẬT" : "Tự ghi: TẮT",
                    active: manager.autoRecordEnabled,
                    activeColor: Color(red: 0.14, green: 0.56, blue: 0.94),
                    activeIconColor: .white
                ) {
                    manager.autoRecordEnabled.toggle()
                }
            }
        }
    }

    private var inCallDTMFKeypad: some View {
        VStack(spacing: 12) {
            Text(dtmfEntered.isEmpty ? "Nhập phím DTMF (1-9, *, #)" : dtmfEntered)
                .font(.headline.monospaced())
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)

            let rows = [
                ["1", "2", "3"],
                ["4", "5", "6"],
                ["7", "8", "9"],
                ["*", "0", "#"]
            ]
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 22) {
                    ForEach(row, id: \.self) { digit in
                        Button {
                            dtmfEntered.append(digit)
                            if let ch = digit.first {
                                manager.sendDTMF(ch)
                            }
                        } label: {
                            Text(digit)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 64, height: 64)
                                .background(Color.white.opacity(0.14))
                                .clipShape(Circle())
                        }
                    }
                }
            }

            Button("Ẩn bàn phím") {
                showInCallKeypad = false
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.top, 4)
        }
    }

    private var incomingActionRow: some View {
        HStack(spacing: 70) {
            VStack(spacing: 8) {
                Button {
                    manager.declineIncomingCall()
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 74, height: 74)
                        .background(Color(red: 0.94, green: 0.22, blue: 0.28))
                        .clipShape(Circle())
                }
                Text("Từ chối")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }

            VStack(spacing: 8) {
                Button {
                    manager.answerIncomingCall()
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 74, height: 74)
                        .background(Color(red: 0.12, green: 0.84, blue: 0.48))
                        .clipShape(Circle())
                }
                Text("Nghe máy")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(.bottom, 16)
    }

    private func callActionCircle(
        icon: String,
        title: String,
        active: Bool,
        activeColor: Color,
        activeIconColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(active ? activeIconColor : .white)
                    .frame(width: 68, height: 68)
                    .background(active ? activeColor : Color.white.opacity(0.13))
                    .overlay(
                        Circle().stroke(
                            active ? activeColor.opacity(0.8) : Color.white.opacity(0.12),
                            lineWidth: 1
                        )
                    )
                    .clipShape(Circle())

                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }
}
