import SalemCore
import SalemLibrary
import SalemSourceHTTP
import SalemSync
import SwiftUI

/// Adds a server (then its folders are chosen), or edits one: name, address, and a user and password once the server
/// asks for them; checked by listing the server before saving.
struct ServerForm: View {
    let kind: Source.Kind
    let editing: Source?
    let onDone: () -> Void
    private var app: AppDelegate { .shared }
    @State private var name = ""
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var error: String?
    @State private var connecting = false
    /// The server asked to sign in (a `401`), the one edited has a user, or it's Subsonic (always with a user).
    @State private var showsCredentials = false
    @FocusState private var focusesUser: Bool
    /// Signed in while adding: its folders are chosen next.
    @State private var connected: Connected?
    @State private var choice = FolderChoice([])

    /// A new server that answered, and what it was asked with.
    struct Connected: Hashable {
        let source: Source
        let password: String?
        let remote: any RemoteSource

        static func == (a: Self, b: Self) -> Bool { a.source == b.source }
        func hash(into hasher: inout Hasher) { hasher.combine(source.url) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(host ?? String(localized: "Name")))
                    TextField(
                        "Address", text: $address,
                        prompt: Text(
                            kind == .subsonic
                                ? "music.example.com or 192.168.1.20:4533" : "music.example.com or 192.168.1.20"
                        )
                    )
                    .urlKeyboard()
                    .textContentType(.URL)
                    .noAutocapitalization()
                    .autocorrectionDisabled()
                } header: {
                    Text("Server")
                } footer: {
                    if showsCredentials, let url, HTTP.isOnLocalNetwork(url) {
                        Text("Not encrypted: others on your network can see the password.")
                    }
                }
                Section {
                    if showsCredentials {
                        TextField("User", text: $user)
                            .textContentType(.username)
                            .noAutocapitalization()
                            .autocorrectionDisabled()
                            .focused($focusesUser)
                        SecureField(
                            "Password", text: $password,
                            prompt: Text(editing?.user == nil ? "Password" : "Unchanged")
                        )
                        .textContentType(.password)
                    }
                } header: {
                    if showsCredentials { Text("Credentials") }
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle(
                editing != nil ? "Edit Server" : kind == .subsonic ? "Add Subsonic Server" : "Add WebDAV Server"
            )
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { onDone() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if connecting {
                        ProgressView()
                    } else {
                        Button(editing == nil ? "Next" : "Save", role: .confirm) { Task { await connect() } }
                            .disabled(
                                url == nil || (kind == .subsonic && user.isEmpty)
                                    || (!user.isEmpty && editing?.user == nil && password.isEmpty))
                    }
                }
            }
            .navigationDestination(item: $connected) { connected in
                FolderBrowser(remote: connected.remote, path: "", choice: $choice) { choice in
                    var source = connected.source
                    source.folders = choice.folders.sorted()
                    do {
                        try await app.servers.save(source, password: connected.password)
                    } catch {
                        app.reportFailure("Save server", error)
                    }
                    onDone()
                }
            }
        }
        .formStyle(.grouped)
        .sheetSizeOnMac()
        .interactiveDismissDisabled(connecting)
        .onAppear {
            showsCredentials = kind == .subsonic
            guard let editing else { return }
            (name, address, user) = (editing.name, editing.url?.absoluteString ?? "", editing.user ?? "")
            showsCredentials = showsCredentials || editing.user != nil
        }
    }

    /// The address as typed. Without a scheme: `http://` for an address on the local network (`192.168.1.20`,
    /// `nas.local`), `https://` otherwise.
    private var url: URL? {
        let typed = address.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return nil }
        if typed.contains("://") { return URL(string: typed) }
        if let local = URL(string: "http://" + typed), HTTP.isOnLocalNetwork(local) { return local }
        return URL(string: "https://" + typed)
    }

    private var host: String? { url?.host() }

    /// Lists the server's top folder, with credentials if a user is given, so a wrong address or password shows now;
    /// then saves (an edit) or goes on to choose folders (a new server). A server that asks to sign in shows the
    /// credentials' fields.
    private func connect() async {
        guard let url else { return }
        connecting = true
        defer { connecting = false }
        error = nil
        do {
            let user = user.isEmpty ? nil : user
            var password: String? = password.isEmpty ? nil : password
            let stored = editing.flatMap { old in
                old.url.flatMap { url in old.user.flatMap { try? Keychain().password(for: url, user: $0) } }
            }
            let check = user == nil ? nil : password ?? stored
            guard user == nil || check != nil,
                let remote = try app.servers.browser(kind, url: url, user: user, password: check)
            else {
                throw RemoteSourceError.unauthorized
            }
            do {
                _ = try await remote.list("")
            } catch RemoteSourceError.unauthorized where !showsCredentials {
                showsCredentials = true
                focusesUser = true
                return
            }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            var source = editing ?? Source(kind: kind, name: "")
            (source.name, source.url, source.user) = (
                trimmed.isEmpty ? host ?? String(localized: "Server") : trimmed, url, user
            )
            if let editing {
                if user != nil, password == nil, url != editing.url || user != editing.user { password = stored }
                try await app.servers.save(source, password: password, replacing: editing)
                onDone()
            } else {
                connected = Connected(source: source, password: check, remote: remote)
            }
        } catch {
            self.error = message(for: error)
        }
    }
}

/// A saved server's folders, chosen in a sheet; saving syncs it.
struct FolderChooser: View {
    let source: Source
    let onDone: () -> Void
    private var app: AppDelegate { .shared }
    @State private var choice: FolderChoice

    init(source: Source, onDone: @escaping () -> Void) {
        self.source = source
        self.onDone = onDone
        _choice = State(initialValue: FolderChoice(source.folders))
    }

    var body: some View {
        NavigationStack {
            Group {
                if let remote = try? app.servers.browser(for: source) {
                    FolderBrowser(remote: remote, path: "", choice: $choice) { choice in
                        var source = source
                        source.folders = choice.folders.sorted()
                        do {
                            try await app.servers.save(source, password: nil)
                        } catch {
                            app.reportFailure("Save folders", error)
                        }
                        onDone()
                    }
                } else {
                    ContentUnavailableView(
                        "Sign In First", systemImage: "key",
                        description: Text(message(for: RemoteSourceError.unauthorized)))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { onDone() }
                }
            }
        }
        .sheetSizeOnMac()
    }
}

/// One level of a server's folders, listed as it opens: a checkmark chooses a folder (with everything inside it), a
/// tap opens it. Every level edits the same choice and can save it.
private struct FolderBrowser: View {
    let remote: any RemoteSource
    let path: RemotePath
    @Binding var choice: FolderChoice
    let onSave: (FolderChoice) async -> Void
    @State private var folders: [RemotePath]?
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Try Again") { Task { await load() } }
            } else if let folders {
                if folders.isEmpty { Text("No folders inside.").foregroundStyle(.secondary) }
                ForEach(folders, id: \.self) { folder in
                    let covered = choice.covers(folder)
                    let inherited = covered && !choice.folders.contains(folder)
                    HStack {
                        Button {
                            choice.toggle(folder)
                        } label: {
                            let partly = !covered && choice.hasChosen(inside: folder)
                            Image(
                                systemName: covered ? "checkmark.circle.fill" : partly ? "minus.circle.fill" : "circle"
                            )
                            .font(.title2)
                            .foregroundStyle(covered || partly ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        }
                        .buttonStyle(.borderless)
                        .disabled(inherited)
                        .accessibilityLabel(name(of: folder))
                        .accessibilityAddTraits(covered ? .isSelected : [])
                        NavigationLink(name(of: folder)) {
                            FolderBrowser(remote: remote, path: folder, choice: $choice, onSave: onSave)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(path.isEmpty ? String(localized: "Choose Folders") : name(of: path))
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    ProgressView()
                } else {
                    Button("Save", systemImage: "checkmark", role: .confirm) {
                        saving = true
                        Task { await onSave(choice) }
                    }
                    .disabled(choice.folders.isEmpty)
                }
            }
        }
        .task { await load() }
    }

    private func name(of folder: RemotePath) -> String {
        folder.split(separator: "/").last.map(String.init) ?? folder
    }

    private func load() async {
        error = nil
        do {
            folders = try await remote.list(path).filter(\.isDirectory).map(\.path)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            self.error = message(for: error)
        }
    }
}
