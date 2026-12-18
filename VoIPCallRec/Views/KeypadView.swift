import AudioToolbox
import SwiftUI

struct KeypadView: View {
    @ObservedObject var manager: VoIPCallManager
    let onOpenSIPSettings: () -> Void

    @State private var dialedNumber: String = ""

    private let keys: [[(main: String, sub: String)]] = [
        [("1", " "), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", " "), ("0", "+"), ("#", " ")]
    ]

    private var statusColor: Color {
        switch manager.registrationState {
        case .registered: return Color(red: 0.12, green: 0.82, blue: 0.52)
        case .registering: return .orange
        case .failed: return Color(red: 0.96, green: 0.28, blue: 0.36)
        case .unconfigured, .disconnected: return .gray
        }
    }

    var body: some View {
        ZStack {
            Color(red: 0.045, green: 0.065, blue: 0.095)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                // Thanh trạng thái SIP + nút bật/tắt tự ghi âm
                HStack(spacing: 8) {
                    Button(action: onOpenSIPSettings) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 8, height: 8)
                            Text(manager.registrationState.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.09))
                        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                        .clipShape(Capsule())
                    }

                    Spacer()

                    Button {
                        manager.autoRecordEnabled.toggle()
                        manager.showToast(
                            manager.autoRecordEnabled
                                ? "Đã BẬT tự động ghi âm mọi cuộc gọi"
                                : "Đã TẮT tự động ghi âm (vẫn bấm tay được khi gọi)"
                        )
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: manager.autoRecordEnabled ? "record.circle.fill" : "record.circle")
                                .foregroundStyle(manager.autoRecordEnabled ? .red : .gray)
                            Text(manager.autoRecordEnabled ? "Tự ghi: BẬT" : "Tự ghi: TẮT")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            manager.autoRecordEnabled
                                ? Color.red.opacity(0.22)
                                : Color.white.opacity(0.09)
                        )
                        .overlay(
                            Capsule().stroke(
                                manager.autoRecordEnabled ? Color.red.opacity(0.55) : Color.white.opacity(0.12),
                                lineWidth: 1
                            )
                        )
                        .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer(minLength: 4)

                // Hiển thị số đang bấm & tên danh bạ khớp
                VStack(spacing: 4) {
                    Text(dialedNumber.isEmpty ? "Nhập số hoặc SIP" : dialedNumber)
                        .font(.system(size: dialedNumber.count > 12 ? 26 : 34, weight: .semibold, design: .rounded))
                        .foregroundStyle(dialedNumber.isEmpty ? .white.opacity(0.28) : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                        .padding(.horizontal, 20)

                    if let contactName = manager.lookupContactName(for: dialedNumber) {
                        Text(contactName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(red: 0.14, green: 0.84, blue: 0.56))
                    } else if dialedNumber == "*99" {
                        Text("Chế độ gọi thử Echo • Kiểm tra ghi âm 2 chiều")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    } else {
                        Text(" ")
                            .font(.caption)
                    }
                }
                .frame(height: 62)

                // Lưới bàn phím số kiểu iOS kính tối
                VStack(spacing: 14) {
                    ForEach(0..<keys.count, id: \.self) { row in
                        HStack(spacing: 22) {
                            ForEach(keys[row], id: \.main) { key in
                                KeypadDigitButton(
                                    main: key.main,
                                    sub: key.sub,
                                    onTap: {
                                        appendDigit(key.main)
                                    },
                                    onLongPress: key.main == "0" ? {
                                        appendDigit("+")
                                    } : nil
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 4)

                // Hàng nút hành động: Gọi thử Echo | Nút Gọi xanh | Xóa số
                HStack(spacing: 28) {
                    Button {
                        manager.startTestEchoCall()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "waveform")
                                .font(.system(size: 18, weight: .semibold))
                            Text("Thử *99")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 64, height: 64)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Circle())
                    }

                    Button {
                        let target = dialedNumber.trimmingCharacters(in: .whitespacesAndNewlines)
                        if target.isEmpty {
                            if let last = manager.callLogs.first {
                                dialedNumber = last.remoteAddress
                            } else {
                                manager.showToast("Nhập số cần gọi hoặc bấm \"Thử *99\" để test ghi âm")
                            }
                        } else {
                            manager.startCall(to: target)
                        }
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 74, height: 74)
                            .background(
                                LinearGradient(
                                    colors: [Color(red: 0.12, green: 0.84, blue: 0.48), Color(red: 0.06, green: 0.65, blue: 0.42)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .clipShape(Circle())
                            .shadow(color: Color(red: 0.10, green: 0.80, blue: 0.48).opacity(0.45), radius: 12, y: 4)
                    }

                    Button {
                        if !dialedNumber.isEmpty {
                            dialedNumber.removeLast()
                        }
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(dialedNumber.isEmpty ? .white.opacity(0.22) : .white.opacity(0.85))
                            .frame(width: 64, height: 64)
                    }
                    .disabled(dialedNumber.isEmpty)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                            dialedNumber = ""
                        }
                    )
                }
                .padding(.top, 4)

                Spacer(minLength: 10)
            }
        }
    }

    private func appendDigit(_ digit: String) {
        let impact = UIImpactFeedbackGenerator(style: .light)
        impact.impactOccurred()
        AudioServicesPlaySystemSound(1104)
        dialedNumber.append(digit)
    }
}

private struct KeypadDigitButton: View {
    let main: String
    let sub: String
    let onTap: () -> Void
    let onLongPress: (() -> Void)?

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 1) {
                Text(main)
                    .font(.system(size: 30, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                Text(sub)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                    .tracking(1.2)
            }
            .frame(width: 76, height: 76)
            .background(Color.white.opacity(0.10))
            .overlay(Circle().stroke(Color.white.opacity(0.10), lineWidth: 1))
            .clipShape(Circle())
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                onLongPress?()
            }
        )
    }
}
