import SwiftUI

struct ContentView: View {
    @ObservedObject var manager = VoIPCallManager.shared
    @State private var selectedTab: Int = 0

    private let accentEmerald = Color(red: 0.10, green: 0.80, blue: 0.52)

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                KeypadView(
                    manager: manager,
                    onOpenSIPSettings: { selectedTab = 3 }
                )
                .tabItem {
                    Label("Bàn phím", systemImage: "circle.grid.3x3.fill")
                }
                .tag(0)

                RecentsView(
                    manager: manager,
                    onOpenRecordingsTab: { selectedTab = 2 }
                )
                .tabItem {
                    Label("Gần đây", systemImage: "clock.fill")
                }
                .tag(1)

                RecordingsView(manager: manager)
                    .tabItem {
                        Label("Ghi âm", systemImage: "waveform.circle.fill")
                    }
                    .tag(2)

                ContactsAndSIPView(manager: manager)
                    .tabItem {
                        Label("Danh bạ & SIP", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    .tag(3)
            }
            .tint(accentEmerald)

            // Màn hình cuộc gọi toàn màn hình khi có cuộc gọi đến / đi / đang đàm thoại
            if manager.activeCall != nil {
                ActiveCallView(manager: manager)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(50)
            }

            // Thông báo nổi gọn nhẹ
            if let toast = manager.toastMessage {
                VStack {
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color(red: 0.12, green: 0.15, blue: 0.22).opacity(0.96))
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: manager.activeCall != nil)
        .animation(.easeInOut(duration: 0.2), value: manager.toastMessage)
    }
}
