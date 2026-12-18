import SwiftUI

struct ContactsAndSIPView: View {
    @ObservedObject var manager: VoIPCallManager

    @State private var sectionIndex: Int = 0
    @State private var draftConfig: SIPAccountConfig = SIPAccountConfig()
    @State private var portText: String = "5060"
    @State private var contactSearch: String = ""
    @State private var showSIPLogs: Bool = false

    private var filteredContacts: [PhoneContactItem] {
        let q = contactSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return manager.contacts }
        return manager.contacts.filter { contact in
            contact.fullName.localizedCaseInsensitiveContains(q) ||
            contact.phoneNumbers.contains(where: { $0.localizedCaseInsensitiveContains(q) })
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.045, green: 0.065, blue: 0.095)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    Picker("Chế độ", selection: $sectionIndex) {
                        Text("Tài khoản SIP & Ghi âm").tag(0)
                        Text("Danh bạ iPhone").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    if sectionIndex == 0 {
                        sipSettingsForm
                    } else {
                        contactsSection
                    }
                }
            }
            .navigationTitle(sectionIndex == 0 ? "Cài đặt SIP & Ghi âm" : "Danh bạ")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                draftConfig = manager.sipConfig
                portText = String(manager.sipConfig.port)
            }
        }
    }

    private var sipSettingsForm: some View {
        Form {
            Section("Trạng thái kết nối tổng đài VoIP/SIP") {
                HStack {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    Text(manager.registrationState.label)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }

                HStack(spacing: 12) {
                    Button {
                        var cfg = draftConfig
                        cfg.port = Int(portText) ?? 5060
                        manager.saveAndConnectSIP(cfg)
                        manager.showToast("Đang kết nối tới \(cfg.server):\(cfg.port)...")
                    } label: {
                        Label("Lưu & Kết nối SIP", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(draftConfig.server.trimmingCharacters(in: .whitespaces).isEmpty ||
                              draftConfig.username.trimmingCharacters(in: .whitespaces).isEmpty)

                    Spacer()

                    if manager.registrationState.isRegistered {
                        Button("Ngắt", role: .destructive) {
                            manager.disconnectSIP()
                        }
                    }
                }
            }

            Section("Thông tin tài khoản SIP (Asterisk / FreePBX / 3CX / SIP Trunk)") {
                TextField("Máy chủ SIP (vd: sip.linphone.org hoặc 192.168.1.10)", text: $draftConfig.server)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                TextField("Cổng UDP (mặc định 5060)", text: $portText)
                    .keyboardType(.numberPad)

                TextField("Số máy lẻ / Username (vd: 1001)", text: $draftConfig.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                SecureField("Mật khẩu SIP", text: $draftConfig.password)

                TextField("Tên hiển thị (tùy chọn)", text: $draftConfig.displayName)

                TextField("Auth Username (để trống nếu trùng Username)", text: $draftConfig.authUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Picker("Codec âm thanh ưu tiên", selection: $draftConfig.preferredCodec) {
                    ForEach(AudioCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }
            }

            Section("Cài đặt Ghi âm cuộc gọi 2 chiều") {
                Toggle("Tự động ghi âm mọi cuộc gọi", isOn: $manager.autoRecordEnabled)
                Toggle("Ghi Stereo tách kênh (Trái: Tôi / Phải: Đầu dây kia)", isOn: $manager.stereoRecordingEnabled)

                Button {
                    manager.startTestEchoCall()
                } label: {
                    Label("Gọi thử Echo (*99) kiểm tra ghi âm 2 chiều", systemImage: "waveform.circle.fill")
                        .foregroundStyle(Color(red: 0.14, green: 0.84, blue: 0.56))
                }
            }

            Section("Nhật ký SIP (Kiểm tra kết nối)") {
                DisclosureGroup("Xem nhật ký kết nối (\(manager.sipLogs.count))", isExpanded: $showSIPLogs) {
                    if manager.sipLogs.isEmpty {
                        Text("Chưa có gói tin SIP nào được gửi/nhận.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.sipLogs.prefix(20), id: \.self) { line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
            }

            Section("Hướng dẫn nhanh") {
                Text("• Nhập tài khoản SIP của tổng đài công ty (Asterisk, FreePBX, 3CX, Stringee, FPT/Viettel SIP) hoặc tài khoản SIP miễn phí (sip.linphone.org) để gọi điện qua mạng.\n• Khi cuộc gọi kết nối, hệ thống tự thu âm 2 chiều (giọng bạn + giọng đầu dây bên kia) vào file WAV chuẩn, có thể bật/tắt ngay trên màn hình gọi và nghe lại/chia sẻ trong tab Ghi âm.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
    }

    private var contactsSection: some View {
        VStack(spacing: 0) {
            if !manager.contactsAuthorized {
                VStack(spacing: 14) {
                    Spacer()
                    Image(systemName: "person.crop.circle.badge.plus")
                        .font(.system(size: 50))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("Cho phép đọc Danh bạ iPhone")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Giúp hiển thị tên người gọi và bấm gọi VoIP trực tiếp từ danh bạ của bạn.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button {
                        manager.requestContactsAccess()
                    } label: {
                        Text("Cấp quyền Danh bạ")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color(red: 0.12, green: 0.80, blue: 0.50))
                            .clipShape(Capsule())
                    }
                    Spacer()
                }
            } else {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Tìm tên hoặc số điện thoại...", text: $contactSearch)
                        .foregroundStyle(.white)
                }
                .padding(10)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                List {
                    ForEach(filteredContacts) { contact in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(contact.fullName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)

                            ForEach(contact.phoneNumbers, id: \.self) { phone in
                                HStack {
                                    Text(phone)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        manager.startCall(to: phone, displayName: contact.fullName)
                                    } label: {
                                        Label("Gọi VoIP", systemImage: "phone.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color(red: 0.12, green: 0.80, blue: 0.50))
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(Color(red: 0.08, green: 0.10, blue: 0.15))
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private var statusColor: Color {
        switch manager.registrationState {
        case .registered: return Color(red: 0.12, green: 0.82, blue: 0.52)
        case .registering: return .orange
        case .failed: return .red
        case .unconfigured, .disconnected: return .gray
        }
    }
}
