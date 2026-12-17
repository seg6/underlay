import SwiftUI

// MARK: The first time, and a new Linux

struct Welcome: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow
    @State private var hover: Distro?

    var body: some View {
        VStack(spacing: 0) {
            Mark(size: 62)
            Text("Choose a distribution").accessibilityAddTraits(.isHeader).font(.system(size: 28, weight: .bold)).foregroundStyle(Theme.text).padding(.top, 12)
            Text("Choose a Linux system to install or import an existing disk.")
                .font(.system(size: 14)).foregroundStyle(Theme.text2).padding(.top, 8)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(356), spacing: 14), count: model.offered.count == 1 ? 1 : 2), spacing: 14) {
                ForEach(model.offered) { d in
                    Button { model.new(d) } label: {
                        HStack(spacing: 16) {
                            DistroMark(distro: d.rawValue, size: 46)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text(d.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                                    Text(d.release).font(.system(size: 13)).foregroundStyle(Theme.text2)
                                }
                                Text(d.line).font(.system(size: 13)).foregroundStyle(Theme.text2)
                                    .multilineTextAlignment(.leading).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text3)
                        }
                        .padding(.horizontal, 20).frame(height: 106)
                        .background(RoundedRectangle(cornerRadius: 14).fill(hover == d ? Theme.raised : Theme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hover == d ? Theme.accent : Theme.edge))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(d.title) \(d.release)")
                    .accessibilityHint(d.line)
                    .onHover { inside in hover = inside ? d : nil }
                }
            }
            .padding(.top, 34)
            HStack(spacing: 24) {
                Button("Import Disk Image…") { model.chooseImage(in: window) }
                if model.asking {
                    Button("Cancel") { model.cancelNew() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Settings") { model.showSettings() }
                }
            }
            .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.accent).padding(.top, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Field<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text2)
            content.accessibilityLabel(label).textFieldStyle(.plain).font(.system(size: 13.5)).foregroundStyle(Theme.text)
                .padding(.horizontal, 11).frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.ink))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
        }
    }
}

struct NewLinux: View {
    @ObservedObject var model: LibraryModel
    @FocusState private var focus: Int?
    @State private var choosingPassphrase = false

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text2)
    }

    var body: some View {
        let d = model.draft
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                if let image = d.image {
                    Text("Import a Linux disk").font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text)
                    Text((image.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    Note("Underlay copies the disk and keeps its accounts and desktop. The original stays unchanged.")
                } else {
                    HStack(spacing: 14) {
                        DistroMark(distro: d.distro.rawValue, size: 46)
                        Text("Set up \(d.distro.title) \(d.distro.release)").font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text)
                        Spacer()
                        if model.offered.count > 1 {
                            Menu("Change Distribution") {
                                ForEach(model.offered) { k in
                                    Button("\(k.title) \(k.release)") {
                                        model.draft.distro = k
                                        model.draft.desktop = k.desktops[0]
                                    }
                                }
                            }.fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        label("Desktop")
                        HStack(spacing: 2) {
                            ForEach(d.distro.desktops, id: \.self) { k in
                                Button { model.draft.desktop = k } label: {
                                    Text(k.title)
                                        .font(.system(size: 12.5, weight: k == d.desktop ? .semibold : .medium))
                                        .foregroundStyle(k == d.desktop ? Theme.text : Theme.text2)
                                        .frame(maxWidth: .infinity).frame(height: 28)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(k == d.desktop ? Theme.edge : .clear))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(k == d.desktop ? .isSelected : [])
                            }
                        }
                        .padding(2)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.ink))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                        Note(d.distro.line(for: d.desktop))
                    }
                    Divider()
                    Text("Linux account").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    HStack(alignment: .top, spacing: 14) {
                        Field(label: "Username") { TextField("", text: $model.draft.name).focused($focus, equals: 0) }
                        Field(label: "Password") { SecureField("", text: $model.draft.password).focused($focus, equals: 1) }
                        Field(label: "Confirm password") { SecureField("", text: $model.draft.again).focused($focus, equals: 2) }
                    }
                    Toggle("Log in automatically", isOn: $model.draft.autologin).toggleStyle(.switch).controlSize(.small)
                        .help("Administrator requests still require your Linux password.")
                    Divider()
                    HStack(spacing: 16) {
                        Image(systemName: d.encrypt ? "lock.fill" : "lock.open")
                            .foregroundStyle(d.encrypt ? Theme.accent : Theme.text2)
                            .frame(width: 20).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Disk encryption").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                            Note(d.encrypt
                                 ? "Set a separate disk passphrase in the next step."
                                 : "The Linux account password does not encrypt the disk.")
                        }
                        Spacer(minLength: 0)
                        Picker("Disk encryption", selection: $model.draft.encrypt) {
                            Text("Off").tag(false)
                            Text("Encrypt").tag(true)
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 152)
                    }
                    if let why = d.problem, !why.isEmpty {
                        Text(why).font(.system(size: 13)).foregroundStyle(Theme.red)
                    }
                }
            }
            .padding(.horizontal, 26).padding(.top, 22).padding(.bottom, 20)
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 10) {
                Note(d.image != nil ? "Copying may take a few minutes." : "Downloads up to 3 GB.")
                Spacer(minLength: 0)
                Button("Cancel") { model.cancelNew() }
                    .ubutton(.secondary).keyboardShortcut(.cancelAction)
                Button(d.image != nil ? "Import Disk" : d.encrypt ? "Set Passphrase…" : "Create Machine") {
                    if d.encrypt && d.image == nil { choosingPassphrase = true }
                    else { model.create() }
                }
                    .ubutton(.primary).keyboardShortcut(.defaultAction).disabled(d.problem != nil)
            }
            .padding(.horizontal, 26).padding(.vertical, 14)
            .background(Theme.side)
        }
        .frame(width: 700)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
        .shadow(color: .black.opacity(0.22), radius: 26, y: 12)
        .sheet(isPresented: $choosingPassphrase) { EncryptionSheet(model: model) }
        .onAppear { if d.image == nil { focus = d.name.isEmpty ? 0 : 1 } }
        .onSubmit {
            if focus == 0 { focus = 1 }
            else if focus == 1 { focus = 2 }
        }
    }
}

/// Keep the recovery credential out of the account draft and its snapshots.
private struct EncryptionSheet: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var remember = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        let problem = DiskCreation.problem(passphrase, confirmation)
        VStack(alignment: .leading, spacing: 16) {
            Label("Encrypt the Linux disk", systemImage: "lock.shield")
                .font(.title2.bold())
            Text("Use at least eight characters. Store the passphrase safely. Underlay can’t recover it.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Disk passphrase", text: $passphrase).focused($focused)
            SecureField("Confirm disk passphrase", text: $confirmation)
            if DiskLock.touchAvailable {
                Toggle("Save a key in Keychain for Touch ID", isOn: $remember).toggleStyle(.switch).controlSize(.small)
            }
            Text("Changing your Linux password won’t change the disk passphrase.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let message = failure ?? problem, !message.isEmpty {
                Text(message).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Back") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Encrypted Machine") {
                    do {
                        let keys = try DiskCreation(passphrase: passphrase, remember: remember)
                        passphrase = ""
                        confirmation = ""
                        dismiss()
                        model.create(encryption: keys)
                    } catch { failure = "Couldn’t generate a disk key. Try again." }
                }
                .keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
        .padding(24).frame(width: 440)
        .onAppear { focused = true }
    }
}

extension LibraryModel.Setup {
    func offersTerminal(machineCount: Int, status: TerminalCommand.Status) -> Bool {
        guard machineCount == 1, status == .available else { return false }
        switch phase {
        case .disk: return true
        case .firstBoot: return !needsAttention
        case .failed, .cancelling: return false
        }
    }

    var needsAttention: Bool {
        if case .failed = phase { return true }
        return phase == .firstBoot && boot.needsAttention
    }

    var message: (title: String, detail: String) {
        switch boot {
        case .booting: return ("Starting Linux", "Preparing your account.")
        case .account: return ("Create your account in Linux", "Open Linux and follow the prompts on the console.")
        case .installing: return ("Installing \(desktop.title)", "Downloading and configuring packages.")
        case .starting: return ("Starting \(desktop == .none ? "the console" : desktop.title)", "Waiting for \(automatic ? "your session" : "the login screen").")
        case .interrupted: return ("\(desktop.title) didn’t finish installing", "Check your connection and retry. Setup keeps your account and disk.")
        case .failed: return ("Linux couldn’t finish setup", "Underlay kept your disk. Open Linux to check the console.")
        case .unreachable: return ("Waiting for a response from Linux", "Open Linux to check the console.")
        case .delayed: return ("Startup is taking longer than usual", "Open Linux to check for a prompt or error. Underlay will keep checking.")
        case .ready: return ("Ready", "")
        }
    }
}

struct SetupPage: View {
    @ObservedObject var model: LibraryModel
    let setup: LibraryModel.Setup

    // Keep the installed confirmation in place as progress updates arrive.
    @State private var initialCommandStatus: TerminalCommand.Status

    init(model: LibraryModel, setup: LibraryModel.Setup) {
        self.model = model
        self.setup = setup
        _initialCommandStatus = State(initialValue: model.preferences.commandStatus)
    }

    /// "Downloading Fedora 45, 212 of 678 MB": what, and how far.
    private var said: (what: String, detail: String) {
        let parts = setup.status.components(separatedBy: ", ")
        return (parts[0], parts.dropFirst().joined(separator: ", "))
    }

    private func bar(_ fraction: Double) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised)
                Capsule().fill(Theme.accent)
                    .frame(width: max(8, g.size.width * min(1, max(0, fraction))))
                    .shadow(color: Theme.accent.opacity(0.5), radius: 6)
                    .animation(.easeOut(duration: 0.5), value: fraction)
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Disk preparation")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }

    var body: some View {
        let m = model.machines.first { $0.id == setup.machine }
        let name = m?.name ?? "Linux"
        let first = setup.phase == .firstBoot
        VStack(alignment: .leading, spacing: 20) {
            PageHead(distro: m?.distro, name: name,
                     line: setup.imported ? "From a disk image" : setup.desktop == .none ? setup.source : "\(setup.source), \(setup.desktop.title)",
                     badge: setup.needsAttention ? ("Needs attention", .off) : ("Setting up", .busy)) {
                if first {
                    if setup.boot == .installing || setup.boot == .interrupted {
                        Button(model.run == .stopping ? "Stopping…" : "Finish Later") {
                            guard Ask.text("Finish setting up later?", "\(name) will power off. Start it again to resume installation on this disk.", button: "Power Off") != nil else { return }
                            if model.setup?.machine == setup.machine { model.powerOff() }
                        }.ubutton(.secondary).disabled(model.run == .stopping)
                    }
                    if setup.boot == .interrupted {
                        Button("Restart and Retry") {
                            guard Ask.text("Restart \(name)?", "Save your work first. Setup will resume on this disk.", button: "Restart") != nil else { return }
                            model.setup?.boot = .booting
                            model.onRestart()
                        }.ubutton(.primary)
                    } else {
                        Button { model.onGo() } label: { Label("Open Linux", systemImage: "arrow.up.right") }
                            .ubutton(.primary).keyboardShortcut(model.settingsMenuOpen ? nil : .defaultAction)
                    }
                } else {
                    Button("Cancel") { model.cancelSetup() }.ubutton(.secondary).disabled(setup.phase == .cancelling)
                }
            }
            .disabled(model.run == .stopping)
            Rectangle().fill(Theme.line).frame(height: 1)
            Group {
                if first {
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            if setup.needsAttention {
                                Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.red)
                            } else {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                            }
                            Text(setup.message.title).accessibilityAddTraits(.isHeader).font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.text)
                        }
                        Note(setup.message.detail)
                        if setup.boot == .interrupted, let log = setup.installLog {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Last messages from Linux").font(.headline).foregroundStyle(Theme.text)
                                ScrollView {
                                    Text(verbatim: log).font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(Theme.text2).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .defaultScrollAnchor(.bottom)
                                .frame(height: 154)
                            }
                            .padding(14).background(Theme.side, in: RoundedRectangle(cornerRadius: 10))
                            .frame(maxWidth: 608)
                        } else {
                            Group {
                                if let frame = model.previews[setup.machine] {
                                    Button { model.onGo() } label: {
                                        ScreenPreview(image: frame, distro: m?.distro, fit: true)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.run == .stopping)
                                    .help("Open Linux")
                                } else {
                                    RoundedRectangle(cornerRadius: 10).fill(Color.black)
                                        .overlay {
                                            Text(Config.previews ? "Waiting for the Linux console…" : "Screen previews are off.")
                                                .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.75))
                                        }
                                }
                            }
                            .frame(maxWidth: 700, maxHeight: 420)
                            .accessibilityLabel("Live Linux console")
                        }
                        if setup.boot == .interrupted {
                            Button("Open Linux") { model.onGo() }.ubutton(.secondary)
                        }
                    }
                } else if setup.phase == .cancelling {
                    ProgressView("Cancelling setup…")
                } else if case .failed(let why) = setup.phase {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(Theme.red)
                        Text("Couldn’t set up \(name)").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.text)
                        let reason = Text(verbatim: why).font(.system(size: 13.5)).foregroundStyle(Theme.text2)
                            .multilineTextAlignment(.center).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 460)
                        ViewThatFits(in: .vertical) {
                            reason
                            ScrollView { reason }
                        }
                        .frame(maxWidth: 480, maxHeight: 144)
                        HStack(spacing: 10) {
                            Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([ImageBuild.log]) }
                                .ubutton(.secondary, .large)
                            Button("Try Again") { model.prepare() }.ubutton(.primary, .large).keyboardShortcut(model.settingsMenuOpen ? nil : .defaultAction)
                        }
                        .padding(.top, 6)
                    }
                } else {
                    VStack(spacing: 0) {
                        DistroMark(distro: m?.distro, size: 76)
                        Text(said.what).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).padding(.top, 22)
                        Text(setup.imported ? "Linux will start from the copy." : "Linux will start automatically.")
                            .font(.system(size: 13.5)).foregroundStyle(Theme.text2).padding(.top, 6)
                        bar(setup.progress).frame(width: 440).padding(.top, 28)
                        HStack {
                            Text(said.detail)
                            Spacer()
                            Text("\(Int(setup.progress * 100))%")
                        }
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text2).monospacedDigit()
                        .frame(width: 440).padding(.top, 10)
                    }
                    .padding(.bottom, 30)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if Bundled.isBundle, setup.offersTerminal(machineCount: model.machines.count, status: initialCommandStatus) {
                Card {
                    TerminalCommandRow(model: model.preferences)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                }
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}
