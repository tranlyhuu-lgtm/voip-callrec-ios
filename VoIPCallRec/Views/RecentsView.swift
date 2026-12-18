import SwiftUI

struct RecentsView: View {
    @ObservedObject var manager: VoIPCallManager
    let onOpenRecordingsTab: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.045, green: 0.065, blue: 0.095)
                    .ignoresSafeArea()

                if manager.callLogs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.badge.questionmark")
                            .font(.system(size: 46))
                            .foregroundStyle(.white.opacity(0.35))
                        Text("Chưa có lịch sử cuộc gọi")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Các cuộc gọi VoIP/SIP và cuộc gọi thử Echo (*99) sẽ hiển thị tại đây kèm liên kết file ghi âm.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else {
                    List {
                        ForEach(manager.callLogs) { log in
                            HStack(spacing: 12) {
                                Image(systemName: log.direction.iconName)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(directionColor(log.direction))
                                    .frame(width: 34, height: 34)
                                    .background(directionColor(log.direction).opacity(0.16))
                                    .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(log.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(log.direction == .missed ? .red : .white)
                                        .lineLimit(1)

                                    HStack(spacing: 6) {
                                        Text(log.direction.label)
                                        Text("•")
                                        Text(CallFormatters.formatDuration(log.durationSeconds))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                    Text(CallFormatters.formatDate(log.date))
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.45))
                                }

                                Spacer()

                                if let rec = manager.findRecording(named: log.recordingFileName) {
                                    Button {
                                        manager.playOrToggleRecording(rec)
                                        onOpenRecordingsTab()
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "waveform")
                                            Text("Nghe")
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.red.opacity(0.75))
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    if log.direction == .testEcho {
                                        manager.startTestEchoCall()
                                    } else {
                                        manager.startCall(to: log.remoteAddress, displayName: log.displayName)
                                    }
                                } label: {
                                    Image(systemName: "phone.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(Color(red: 0.12, green: 0.82, blue: 0.52))
                                        .frame(width: 34, height: 34)
                                        .background(Color(red: 0.12, green: 0.82, blue: 0.52).opacity(0.16))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(Color(red: 0.08, green: 0.10, blue: 0.15))
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Gần đây")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !manager.callLogs.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Xóa hết", role: .destructive) {
                            manager.clearCallLogs()
                        }
                        .font(.footnote)
                    }
                }
            }
        }
    }

    private func directionColor(_ direction: CallDirection) -> Color {
        switch direction {
        case .outgoing: return Color(red: 0.14, green: 0.82, blue: 0.52)
        case .incoming: return Color(red: 0.25, green: 0.65, blue: 0.98)
        case .missed: return .red
        case .testEcho: return .orange
        }
    }
}
