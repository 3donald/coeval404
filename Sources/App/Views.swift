import SwiftUI
import AuthenticationServices

enum Theme {
    static let bg = Color(hex: 0x0E0E0F)
    static let panel = Color(hex: 0x17171A)
    static let line = Color(hex: 0x2A2A2F)
    static let text = Color(hex: 0xF2F2F2)
    static let dim = Color(hex: 0x8D8D95)
    static let accent = Color(hex: 0xD7FF3A)
    static let danger = Color(hex: 0xFF4D3D)
    static let ok = Color(hex: 0x3DDC84)
    static let button = Color(hex: 0x222226)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

func formatSize(_ bytes: Int) -> String {
    var v = Double(bytes)
    let units = ["B", "KB", "MB", "GB", "TB"]
    var i = 0
    while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
    if i == 0 { return "\(bytes) B" }
    return String(format: v < 10 ? "%.1f %@" : "%.0f %@", v, units[i])
}

struct PillButton: View {
    let title: String
    var style: Style = .plain
    var disabled = false
    let action: () -> Void

    enum Style { case plain, primary, danger }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .foregroundColor(style == .primary ? .black : Theme.text)
                .background(Capsule().fill(style == .primary ? Theme.accent : style == .danger ? Theme.danger : Theme.button))
                .overlay(Capsule().stroke(style == .plain ? Theme.line : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var tab = UserDefaults.standard.integer(forKey: "tab")

    var body: some View {
        ZStack {
            TabView(selection: $tab) {
                AttachmentsView()
                    .tabItem { Label("Attachments", systemImage: "paperclip") }.tag(0)
                StorageView()
                    .tabItem { Label("Storage", systemImage: "internaldrive") }.tag(1)
                AccountsView()
                    .tabItem { Label("Accounts", systemImage: "person.crop.circle") }.tag(2)
            }
            .tint(Theme.accent)

            if let busy = model.busy {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 14) {
                    ProgressView().tint(Theme.accent).scaleEffect(1.3)
                    Text(busy).font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center)
                }
                .padding(28)
                .frame(maxWidth: 300)
                .background(RoundedRectangle(cornerRadius: 20).fill(Theme.panel))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Theme.line))
            }

            if let toast = model.toast {
                VStack {
                    Text(toast)
                        .font(.system(size: 14, weight: .medium))
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.button))
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2).fill(model.toastIsError ? Theme.danger : Theme.ok).frame(width: 4).padding(.vertical, 8)
                        }
                        .padding(.horizontal, 16)
                        .onTapGesture { model.toast = nil }
                    Spacer()
                }
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .foregroundColor(Theme.text)
        .preferredColorScheme(.dark)
    }
}

// MARK: Attachments

struct AttachmentsView: View {
    @EnvironmentObject var model: AppModel
    @State private var detail: MailItem?
    @State private var confirm: ConfirmAction?

    enum ConfirmAction: Identifiable {
        case saveAndTrash, trash
        var id: Int { self == .saveAndTrash ? 1 : 2 }
    }

    var body: some View {
        let list = model.visibleItems
        let total = list.reduce(0) { $0 + $1.size }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    (Text("Clean").foregroundColor(Theme.text) + Text("3000").foregroundColor(Theme.accent) + Text(" Mail").foregroundColor(Theme.text))
                        .font(.system(size: 32, weight: .heavy))
                    Text(subtitle).font(.system(size: 14)).foregroundColor(Theme.dim)
                }
                .padding(.horizontal, 22).padding(.top, 14)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach([2, 5, 10, 25], id: \.self) { mb in
                            Button { model.minMB = mb } label: {
                                Text(mb == model.minMB ? "\(mb) MB+" : "\(mb) MB")
                                    .font(.system(size: 14, weight: mb == model.minMB ? .bold : .regular))
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .foregroundColor(mb == model.minMB ? .black : Theme.text)
                                    .background(Capsule().fill(mb == model.minMB ? Theme.accent : Color.clear))
                                    .overlay(Capsule().stroke(mb == model.minMB ? Color.clear : Theme.line))
                            }.buttonStyle(.plain)
                        }
                        Menu {
                            Button("All accounts") { model.accountFilter = nil }
                            ForEach(model.accounts) { a in Button(a.email) { model.accountFilter = a.id } }
                        } label: {
                            Text((model.accountFilter.map { $0.components(separatedBy: "@").first ?? $0 } ?? "All accounts") + " ▾")
                                .font(.system(size: 14))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .overlay(Capsule().stroke(Theme.line))
                        }
                    }
                    .padding(.horizontal, 22).padding(.vertical, 12)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(list.isEmpty ? "No results yet" : "\(list.count) emails with attachments")
                            .font(.system(size: 13)).foregroundColor(Theme.dim)
                        Text(formatSize(total)).font(.system(size: 22, weight: .bold))
                    }
                    Spacer()
                    Button { Task { await model.scan() } } label: {
                        Label("Scan", systemImage: "arrow.clockwise")
                            .font(.system(size: 14, weight: .bold))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .foregroundColor(.black)
                            .background(Capsule().fill(Theme.accent))
                    }.buttonStyle(.plain)
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
                .padding(.horizontal, 22).padding(.bottom, 10)

                if model.accounts.isEmpty {
                    Text("Add your email accounts in the Accounts tab, then tap Scan.")
                        .font(.system(size: 14)).foregroundColor(Theme.dim).padding(22)
                } else if list.isEmpty {
                    Text("Choose the minimum size and tap Scan. Clean3000 Mail lists the emails with the heaviest attachments.")
                        .font(.system(size: 14)).foregroundColor(Theme.dim).padding(22)
                }

                LazyVStack(spacing: 0) {
                    ForEach(list) { item in
                        row(item)
                    }
                }
                Color.clear.frame(height: model.selected.isEmpty ? 20 : 140)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .refreshable { await model.scan() }
        .safeAreaInset(edge: .bottom) {
            if !model.selected.isEmpty { actionBar }
        }
        .sheet(item: $detail) { item in DetailView(item: item).environmentObject(model) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { action in
            Button(action == .saveAndTrash ? "Save + Trash" : "Move to Trash", role: .destructive) {
                let list = model.selectedItems
                Task { await model.trash(list, saveFirst: action == .saveAndTrash) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action == .saveAndTrash
                 ? "The attachments (\(formatSize(model.selectedSize))) are saved in Files first. The emails also disappear from the Mail app. Use Empty Trash in Accounts to free the space right away."
                 : "The attachments are NOT saved. The emails also disappear from the Mail app. Use Empty Trash in Accounts to free the space right away.")
        }
    }

    private var subtitle: String {
        let n = model.accounts.count
        var s = n == 1 ? "1 account" : "\(n) accounts"
        if let d = model.lastScan {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            s += " · last scan " + f.localizedString(for: d, relativeTo: Date())
        }
        return s
    }

    private var confirmTitle: String {
        let n = model.selected.count
        return confirm == .saveAndTrash ? "Save and move \(n) emails to the Trash?" : "Move \(n) emails to the Trash?"
    }

    private func row(_ item: MailItem) -> some View {
        let on = model.selected.contains(item.id)
        return HStack(alignment: .top, spacing: 12) {
            Button {
                if on { model.selected.remove(item.id) } else { model.selected.insert(item.id) }
            } label: {
                ZStack {
                    Circle().stroke(on ? Theme.accent : Color(hex: 0x55555D), lineWidth: 2)
                    if on { Circle().fill(Theme.accent) }
                }
                .frame(width: 22, height: 22)
                .padding(.top, 2)
                .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)

            Button { detail = item } label: {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.subject).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Text([item.sender, item.dateText, item.account.components(separatedBy: "@").last?.components(separatedBy: ".").first ?? ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 13)).foregroundColor(Theme.dim).lineLimit(1)
                        if !item.files.isEmpty {
                            Text(item.files.count > 3 ? "\(item.files.count) files" : item.files.joined(separator: " · "))
                                .font(.system(size: 12.5)).foregroundColor(Theme.accent).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(formatSize(item.size)).font(.system(size: 15, weight: .bold)).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22).padding(.vertical, 13)
        .overlay(alignment: .top) { Rectangle().fill(Color(hex: 0x1F1F23)).frame(height: 1) }
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(model.selected.count) selected · \(formatSize(model.selectedSize))").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Clear") { model.selected = [] }.font(.system(size: 14)).foregroundColor(Theme.dim)
            }
            HStack(spacing: 8) {
                PillButton(title: "Save to Files") { let l = model.selectedItems; Task { _ = await model.save(l) } }
                PillButton(title: "Save + Trash", style: .primary) { confirm = .saveAndTrash }
                PillButton(title: "Trash", style: .danger) { confirm = .trash }
            }
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
        .background(Theme.panel.opacity(0.97).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct DetailView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let item: MailItem
    @State private var confirmTrash = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(item.subject).font(.system(size: 22, weight: .bold))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.from).font(.system(size: 14))
                        Text([item.dateText, item.account].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 13)).foregroundColor(Theme.dim)
                    }
                    HStack {
                        Text("Size").foregroundColor(Theme.dim)
                        Spacer()
                        Text(formatSize(item.size)).bold()
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.panel))
                    Text("Attachments").font(.system(size: 13)).foregroundColor(Theme.dim)
                    VStack(alignment: .leading, spacing: 0) {
                        if item.files.isEmpty {
                            Text("Names not available").foregroundColor(Theme.dim).padding(14)
                        }
                        ForEach(item.files, id: \.self) { f in
                            HStack { Image(systemName: "doc"); Text(f).lineLimit(2) }
                                .font(.system(size: 14)).padding(14)
                                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.panel))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    HStack(spacing: 8) {
                        PillButton(title: "Save to Files") { Task { _ = await model.save([item]) } }
                        PillButton(title: "Save + Trash", style: .primary) { confirmTrash = true }
                    }
                    .padding(.top, 6)
                }
                .padding(22)
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Save and move this email to the Trash?", isPresented: $confirmTrash, titleVisibility: .visible) {
                Button("Save + Trash", role: .destructive) {
                    Task {
                        await model.trash([item], saveFirst: true)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The attachments are saved in Files first. The email also disappears from the Mail app.")
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: Accounts

struct AccountsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var gEmail = ""
    @State private var clientID = ""
    @State private var showHelp = false
    @State private var showPassword = false
    @State private var email = ""
    @State private var password = ""
    @State private var host = ""
    @State private var emptyTarget: MailAccount?
    @State private var removeTarget: MailAccount?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Accounts").font(.system(size: 32, weight: .heavy))
                    Text("Sign-ins stay in the iPhone Keychain").font(.system(size: 14)).foregroundColor(Theme.dim)
                }
                .padding(.top, 14)

                VStack(spacing: 0) {
                    if model.accounts.isEmpty {
                        Text("No account yet. Sign in with the Google accounts you use in the Mail app.")
                            .font(.system(size: 14)).foregroundColor(Theme.dim)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                    ForEach(model.accounts) { a in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.email).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
                                Text(a.usesGoogle ? "Signed in with Google" : "App Password · \(a.host)")
                                    .font(.system(size: 12)).foregroundColor(Theme.ok)
                            }
                            Spacer()
                            Menu {
                                Button("Empty Trash", role: .destructive) { emptyTarget = a }
                                Button("Remove from app") { removeTarget = a }
                            } label: {
                                Text("Manage").font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Capsule().fill(Theme.button))
                                    .overlay(Capsule().stroke(Theme.line))
                            }
                        }
                        .padding(16)
                        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))

                googleCard
                passwordCard

                Text("Saved attachments are in the Files app: On My iPhone > Clean3000 Mail > Clean3000.")
                    .font(.system(size: 13)).foregroundColor(Theme.dim).padding(.top, 4)
            }
            .padding(.horizontal, 22).padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .onAppear { if clientID.isEmpty { clientID = model.savedClientID(for: gEmail) } }
        .confirmationDialog("Empty the Trash of \(emptyTarget?.email ?? "")?", isPresented: Binding(get: { emptyTarget != nil }, set: { if !$0 { emptyTarget = nil } }),
                            titleVisibility: .visible, presenting: emptyTarget) { a in
            Button("Empty Trash", role: .destructive) { Task { await model.emptyTrash(a) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Everything in the Trash of this account is deleted for good. This cannot be undone.")
        }
        .confirmationDialog("Remove \(removeTarget?.email ?? "") from Clean3000 Mail?", isPresented: Binding(get: { removeTarget != nil }, set: { if !$0 { removeTarget = nil } }),
                            titleVisibility: .visible, presenting: removeTarget) { a in
            Button("Remove", role: .destructive) { model.removeAccount(a) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The mailbox stays as it is. Only the app forgets the account.")
        }
    }

    private var googleCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "g.circle.fill").font(.system(size: 20)).foregroundColor(Theme.accent)
                Text("Sign in with Google").font(.system(size: 16, weight: .bold))
            }
            Text("You sign in on Google's own page. No password is typed or kept in this app.")
                .font(.system(size: 13)).foregroundColor(Theme.dim)
            field("Email (e.g. donald@conforma-magazine.com)", text: $gEmail, secure: false, keyboard: .emailAddress)
                .onChange(of: gEmail) { _, new in
                    let saved = model.savedClientID(for: new)
                    if !saved.isEmpty { clientID = saved }
                }
            field("Google Client ID", text: $clientID, secure: false, keyboard: .URL)
            PillButton(title: "Sign in with Google", style: .primary) {
                let e = gEmail, c = clientID
                Task {
                    await model.addGoogleAccount(email: e, clientID: c) { url, scheme in
                        try await webAuth.authenticate(using: url, callbackURLScheme: scheme, preferredBrowserSession: .ephemeral)
                    }
                    if model.accounts.contains(where: { $0.id == e.lowercased().trimmingCharacters(in: .whitespaces) }) { gEmail = "" }
                }
            }
            .padding(.top, 6)
            Button { withAnimation { showHelp.toggle() } } label: {
                Text(showHelp ? "Hide Client ID steps" : "Where do I get the Client ID?")
                    .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.accent)
            }
            .buttonStyle(.plain).padding(.top, 4)
            if showHelp {
                Text("""
                1. On a computer open console.cloud.google.com, signed in with the account of that domain, and create a project.
                2. Google Auth Platform > Branding: app name Clean3000 Mail, Audience: Internal.
                3. APIs and services > Library: enable Gmail API.
                4. Clients > Create client > iOS. Bundle ID: com.donaldgjoka.clean3000mail
                5. Copy the Client ID and paste it here. One Client ID per Google Workspace.
                """)
                .font(.system(size: 13)).foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
    }

    private var passwordCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation { showPassword.toggle() } } label: {
                HStack {
                    Text("Use an App Password instead").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Image(systemName: showPassword ? "chevron.up" : "chevron.down").foregroundColor(Theme.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showPassword {
                Text("For other providers, or Google with an App Password from myaccount.google.com/apppasswords.")
                    .font(.system(size: 13)).foregroundColor(Theme.dim)
                field("Email", text: $email, secure: false, keyboard: .emailAddress)
                field("App Password", text: $password, secure: true, keyboard: .default)
                field("IMAP server (leave empty: automatic)", text: $host, secure: false, keyboard: .URL)
                PillButton(title: "Add account") {
                    let e = email, p = password, h = host
                    Task {
                        await model.addAccount(email: e, password: p, host: h)
                        if model.accounts.contains(where: { $0.id == e.lowercased().trimmingCharacters(in: .whitespaces) }) {
                            email = ""; password = ""; host = ""
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.line))
    }

    private func field(_ placeholder: String, text: Binding<String>, secure: Bool, keyboard: UIKeyboardType) -> some View {
        Group {
            if secure {
                SecureField("", text: text, prompt: Text(placeholder).foregroundColor(Theme.dim))
            } else {
                TextField("", text: text, prompt: Text(placeholder).foregroundColor(Theme.dim))
                    .keyboardType(keyboard)
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.system(size: 15))
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x101012)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
    }
}
