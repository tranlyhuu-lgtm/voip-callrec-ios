import SwiftUI

struct RecordingsView: View {
    @ObservedObject var manager: VoIPCallManager
    @State private var searchText: String = ""

    private var filteredRecordings: [CallRecordingItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return manager.recordings }
        return manager.recordings.filter {
            $0.contactLabel.localizedCaseInsensitiveContains(q) ||
            $0.fileName.localizedCaseInsensitiveContains(q)
        }
    }

    private var activePlayingItem: CallRecordingItem? {
        guard let id = manager.playingRecordingID else { return nil }
        return manager.recordings.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.045, green: 0.065, blue: 0.095)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    if let playing = activePlayingItem {
                        inlinePlayerCard(for: playing)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }

                    if filteredRecordings.isEmpty {
                        VStack(spacing: 12) {
                            Spacer()
                            Image(systemName: "waveform.badge.mic")
                                .font(.system(size: 48))
                                .foregroundStyle(.white.opacity(0.35))
                            Text("Chưa có bản ghi âm cuộc gọi nào")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("Mọi cuộc gọi VoIP/SIP khi bật Ghi âm sẽ tự động lưu tại đây (định dạng WAV chuẩn, mở được cả trong ứng dụng Tệp / Files).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 30)

                            Button {
                                manager.startTestEchoCall()
                            } label: {
                                Label("Gọi thử *99 để tạo bản ghi mẫu", systemImage: "waveform")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 11)
                                    .background(Color(red: 0.10, green: 0.78, blue: 0.50))
                                    .clipShape(Capsule())
                            }
                            .padding(.top, 6)
                            Spacer()
                        }
                    } else {
                        List {
                            ForEach(filteredRecordings) { item in
                                let isCurrent = (manager.playingRecordingID == item.id)
                                HStack(spacing: 12) {
                                    Button {
                                        manager.playOrToggleRecording(item)
                                    } label: {
                                        Image(systemName: (isCurrent && manager.isPlaybackPlaying) ? "pause.circle.fill" : "play.circle.fill")
                                            .font(.system(size: 36))
                                            .foregroundStyle(isCurrent ? Color(red: 0.96, green: 0.28, blue: 0.36) : Color(red: 0.14, green: 0.82, blue: 0.52))
                                    }
                                    .buttonStyle(.plain)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.contactLabel)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)

                                        HStack(spacing: 6) {
                                            Text(CallFormatters.formatDuration(item.durationSeconds))
                                            Text("•")
                                            Text(CallFormatters.formatFileSize(item.fileSizeBytes))
                                            Text("•")
                                            Text(item.isStereo ? "Stereo 2ch" : "2 chiều")
                                                .foregroundStyle(Color(red: 0.25, green: 0.65, blue: 0.98))
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)

                                        Text(CallFormatters.formatDate(item.date))
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.45))
                                    }

                                    Spacer()

                                    ShareLink(item: item.fileURL) {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white.opacity(0.85))
                                            .frame(width: 34, height: 34)
                                            .background(Color.white.opacity(0.10))
                                            .clipShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 4)
                                .listRowBackground(
                                    isCurrent
                                        ? Color(red: 0.12, green: 0.22, blue: 0.20)
                                        : Color(red: 0.08, green: 0.10, blue: 0.15)
                                )
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        manager.deleteRecording(item)
                                    } label: {
                                        Label("Xóa", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("Ghi âm cuộc gọi")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Tìm theo tên hoặc số...")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        manager.refreshRecordings()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }

    private func inlinePlayerCard(for item: CallRecordingItem) -> some View {
        VStack(spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.contactLabel)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(item.fileName)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    manager.cyclePlaybackRate()
                } label: {
                    Text(String(format: "%.2gx", manager.playbackRate))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                }
                Button {
                    manager.stopRecordingPlayback()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.65))
                        .font(.title3)
                }
            }

            Slider(
                value: Binding(
                    get: { manager.playbackCurrentTime },
                    set: { manager.seekPlayback(to: $0) }
                ),
                in: 0...max(0.1, manager.playbackDuration)
            )
            .tint(Color(red: 0.14, green: 0.82, blue: 0.52))

            HStack {
                Text(CallFormatters.formatDuration(manager.playbackCurrentTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))

                Spacer()

                HStack(spacing: 22) {
                    Button {
                        manager.seekPlayback(to: manager.playbackCurrentTime - 10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title3)
                            .foregroundStyle(.white)
                    }

                    Button {
                        manager.playOrToggleRecording(item)
                    } label: {
                        Image(systemName: manager.isPlaybackPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(Color(red: 0.14, green: 0.82, blue: 0.52))
                    }

                    Button {
                        manager.seekPlayback(to: manager.playbackCurrentTime + 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title3)
                            .foregroundStyle(.white)
                    }
                }

                Spacer()

                Text(CallFormatters.formatDuration(manager.playbackDuration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(14)
        .background(Color(red: 0.10, green: 0.14, blue: 0.21))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.12), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
