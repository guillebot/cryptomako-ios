import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CryptoMakoShared
import CryptoMakoVault

struct ContentView: View {
    @EnvironmentObject private var list: VaultListModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            VaultListView()
                .navigationTitle("CryptoMako")
                .navigationDestination(for: String.self) { id in
                    if let vault = list.vault(id: id) {
                        VaultDetailView()
                            .environmentObject(vault)
                    } else {
                        Text("This vault was removed.")
                            .foregroundStyle(.secondary)
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let vault = list.activeVault, vault.isUnlocked {
                Task { await vault.importShareInbox() }
            }
        }
    }
}

// MARK: - Vault list

struct VaultListView: View {
    @EnvironmentObject private var list: VaultListModel
    @State private var showAddVault = false

    var body: some View {
        List {
            if let problem = list.startupError {
                Section {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if list.vaults.isEmpty {
                Section {
                    Text("No vaults yet. Add an existing Cryptomator vault from an S3 bucket, or create a new one in an empty bucket.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        showAddVault = true
                    } label: {
                        Label("Add Vault", systemImage: "plus.circle")
                    }
                }
            } else {
                Section("Vaults") {
                    ForEach(list.vaults) { vault in
                        NavigationLink(value: vault.id) {
                            VaultRow(vault: vault)
                        }
                    }
                }
            }
            if !list.orphanedSources.isEmpty {
                Section("Backup sources without a vault") {
                    Text("These folders were backing up into a vault that was removed. They are skipped until you remove them and add the folder again from another vault.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    ForEach(list.orphanedSources) { source in
                        HStack {
                            Text(source.displayName)
                            Text("→ removed vault")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(role: .destructive) {
                                list.removeOrphanedSource(id: source.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(source.displayName)")
                        }
                    }
                }
            }
            Section("About") {
                Text("Each vault gets its own Files location after it unlocks. Writes succeed only after the remote upload or delete. Share → CryptoMako imports into the current folder of the vault you opened last.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .toolbar {
            if list.vaults.count > 1 {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Lock All") {
                        Task { await list.lockAll() }
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAddVault = true
                } label: {
                    Label("Add Vault", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddVault) {
            AddVaultView()
        }
    }
}

struct VaultRow: View {
    @ObservedObject var vault: VaultAppModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: vault.isUnlocked ? "lock.open.fill" : "lock.fill")
                .foregroundStyle(vault.isUnlocked ? Color.green : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(vault.profile.name)
                    .font(.body)
                Text(vault.profile.locationSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if vault.backupActive {
                    Text("\(vault.backupTransferMode == .sync ? "Syncing" : "Backing up") \(vault.backupDone)/\(vault.backupTotal)")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                } else if case .error = vault.phase {
                    Text("Unlock failed")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - One vault

struct VaultDetailView: View {
    @EnvironmentObject private var model: VaultAppModel
    @EnvironmentObject private var list: VaultListModel
    @State private var keyBackupFolder: URL?

    var body: some View {
        Group {
            switch model.phase {
            case .locked, .unlocking, .error:
                ConnectionView(keyBackupFolder: $keyBackupFolder)
            case .browsing:
                BrowseView()
            }
        }
        .navigationTitle(model.profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { list.noteActive(model.id) }
        .toolbar {
            if case .browsing = model.phase {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { keyBackupFolder = await model.backupVaultKey() }
                        } label: {
                            Label("Back Up Vault Key…", systemImage: "key")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Lock") { Task { await model.lock() } }
                }
            }
        }
        .sheet(item: Binding(
            get: { model.previewText.map { PreviewPayload(title: model.previewTitle ?? "File", text: $0) } },
            set: { if $0 == nil { model.previewText = nil; model.previewTitle = nil } }
        )) { payload in
            NavigationStack {
                ScrollView {
                    Text(payload.text)
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle(payload.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            model.previewText = nil
                            model.previewTitle = nil
                        }
                    }
                }
            }
        }
        .sheet(item: Binding(
            get: { keyBackupFolder.map { ExportItem(url: $0) } },
            set: { if $0 == nil, let folder = keyBackupFolder { VaultAppModel.discardKeyBackup(folder); keyBackupFolder = nil } }
        )) { item in
            KeyBackupExportView(folder: item.url) { saved in
                model.statusMessage = saved
                    ? "Vault key saved. " + VaultKeyBackup.explanation
                    : "Back Up Vault Key cancelled; nothing was saved."
                VaultAppModel.discardKeyBackup(item.url)
                keyBackupFolder = nil
            }
        }
    }
}

private struct PreviewPayload: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

private struct ExportItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// Explains the key files, then hands the folder to the system "Save to Files" picker.
struct KeyBackupExportView: View {
    let folder: URL
    let onDone: (Bool) -> Void
    @State private var showPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("CryptoMako copied this vault's masterkey.cryptomator and vault.cryptomator, exactly as stored and never decrypted, into “\(folder.lastPathComponent)”.")
                    Text(VaultKeyBackup.explanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        showPicker = true
                    } label: {
                        Label("Save to Files…", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .navigationTitle("Back Up Vault Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDone(false) }
                }
            }
            .sheet(isPresented: $showPicker) {
                ExportPicker(urls: [folder]) { saved in
                    showPicker = false
                    if saved { onDone(true) }
                }
            }
        }
    }
}

/// UIDocumentPicker in export mode (copies; never moves our temp folder).
struct ExportPicker: UIViewControllerRepresentable {
    let urls: [URL]
    var onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onFinish(true) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish(false) }
    }
}

// MARK: - Per-vault options (shown while locked)

struct VaultOptionsSection: View {
    @EnvironmentObject private var model: VaultAppModel
    @EnvironmentObject private var list: VaultListModel
    @Binding var keyBackupFolder: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var showRename = false
    @State private var newName = ""
    @State private var renameError: String?
    @State private var confirmRemove = false

    var body: some View {
        Section {
            Toggle("Unlock when the app opens", isOn: Binding(
                get: { model.settings.autoReconnect },
                set: { model.setUnlockOnLaunch($0) }
            ))
            Button {
                Task { keyBackupFolder = await model.backupVaultKey() }
            } label: {
                Label("Back Up Vault Key…", systemImage: "key")
            }
            .disabled(model.isBusy)
            Button {
                newName = model.profile.name
                renameError = nil
                showRename = true
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            Button(role: .destructive) {
                confirmRemove = true
            } label: {
                Label("Remove Vault from This Device…", systemImage: "minus.circle")
            }
        } header: {
            Text("Vault")
        } footer: {
            Text("Locking removes this vault from the Files app on this device, so iOS deletes its downloaded copies and file list (on Mac this is the “Remove from Mac when locked” option; on iOS it's always on). Unlocking adds it back. Back Up Vault Key copies the two key files without decrypting them and works while locked.")
        }
        .alert("Rename Vault", isPresented: $showRename) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = newName
                Task {
                    if let problem = await model.rename(to: name) {
                        model.statusMessage = "Rename failed: \(problem)"
                        model.lastError = problem
                    }
                }
            }
        } message: {
            Text("Also renames the vault's Files location.")
        }
        .confirmationDialog(
            "Remove “\(model.profile.name)” from this device?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            Button("Remove Vault", role: .destructive) {
                let id = model.id
                Task {
                    do {
                        try await list.removeVault(id: id)
                        dismiss()
                    } catch {
                        model.statusMessage = "Remove failed: \(error.localizedDescription)"
                        model.lastError = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This forgets the connection, the saved secret key and password, and removes its Files location. Nothing in the bucket is deleted; you can add the vault again later.")
        }
    }
}

// MARK: - Add Vault / Create New Vault

struct AddVaultView: View {
    @EnvironmentObject private var list: VaultListModel
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case open, create
        var id: String { rawValue }
    }

    @State private var mode: Mode = .open
    @State private var settings = VaultSettings()
    @State private var name = ""
    @State private var nameEdited = false
    @State private var secretKey = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var error: String?

    private var suggestedName: String {
        VaultDisplayName.suggested(for: settings, others: list.names(except: nil))
    }

    private var effectiveName: String {
        nameEdited && !name.trimmingCharacters(in: .whitespaces).isEmpty ? name : suggestedName
    }

    private var nameProblem: String? {
        VaultDisplayName.problem(effectiveName, others: list.names(except: nil))?.description
    }

    private var passwordProblem: String? {
        mode == .create ? VaultCreator.passwordProblem(password, confirm: confirm) : nil
    }

    private var canSubmit: Bool {
        !working && settings.isComplete && (settings.isLocal || !secretKey.isEmpty)
            && !password.isEmpty && nameProblem == nil && passwordProblem == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Action", selection: $mode) {
                        Text("Open Existing Vault").tag(Mode.open)
                        Text("Create New Vault").tag(Mode.create)
                    }
                    .pickerStyle(.segmented)
                    Picker("Storage", selection: $settings.storageMode) {
                        Text("S3 (HTTPS)").tag(VaultSettings.StorageMode.s3)
                        Text("Local fixtures").tag(VaultSettings.StorageMode.local)
                    }
                    .pickerStyle(.segmented)
                }

                if settings.isLocal {
                    Section("Local vault") {
                        TextField("Absolute path to vault/", text: $settings.localVaultPath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } else {
                    S3FieldsSection(settings: $settings, secretKey: $secretKey)
                }

                Section {
                    TextField(suggestedName, text: Binding(
                        get: { nameEdited ? name : "" },
                        set: { name = $0; nameEdited = true }
                    ))
                    .autocorrectionDisabled()
                    if let nameProblem, nameEdited {
                        Text(nameProblem).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Name")
                } footer: {
                    Text("Shown in the vault list and as the vault's Files location.")
                }

                Section {
                    SecureField(mode == .create ? "New vault password" : "Vault password", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if mode == .create {
                        SecureField("Confirm password", text: $confirm)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !password.isEmpty {
                            let strength = PasswordStrength.evaluate(password)
                            Text(strength.label)
                                .font(.caption)
                                .foregroundStyle(strength >= .fair ? Color.green : Color.orange)
                        }
                        if let passwordProblem, !confirm.isEmpty || password.count >= VaultCreator.minimumPasswordLength {
                            Text(passwordProblem).font(.caption).foregroundStyle(.red)
                        }
                    }
                } header: {
                    Text("Password")
                } footer: {
                    if mode == .create {
                        Text("The password can't be recovered. If you forget it, the data in the vault is lost. After creating the vault, use Back Up Vault Key. CryptoMako first checks that the access key can write and delete (with a tiny temporary test file) and never overwrites anything already in the bucket.")
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Add Vault")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(working)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button(mode == .create ? "Create" : "Add") { submit() }
                            .disabled(!canSubmit)
                    }
                }
            }
        }
    }

    private func submit() {
        working = true
        error = nil
        let create = mode == .create
        let name = effectiveName
        Task {
            defer { working = false }
            do {
                _ = try await list.addVault(
                    name: name,
                    settings: settings,
                    secretKey: secretKey,
                    password: password,
                    create: create
                )
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// S3 connection fields shared by Add Vault and a locked vault's connection form.
struct S3FieldsSection: View {
    @Binding var settings: VaultSettings
    @Binding var secretKey: String

    var body: some View {
        Section {
            TextField("Endpoint https://…", text: $settings.endpoint)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("Region", text: $settings.region)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Bucket", text: $settings.bucket)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Prefix (optional)", text: $settings.prefix)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Access key ID", text: $settings.accessKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Secret key", text: $secretKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("S3 (HTTPS only)")
        } footer: {
            Text("Prefix is the folder inside the bucket that holds vault.cryptomator; leave it empty for the bucket root.")
        }
    }
}

struct ConnectionView: View {
    @EnvironmentObject private var model: VaultAppModel
    @Binding var keyBackupFolder: URL?

    private var statusColor: Color {
        if case .error = model.phase { return .red }
        return .secondary
    }

    var body: some View {
        Form {
            Section("Storage") {
                Picker("Mode", selection: $model.settings.storageMode) {
                    Text("S3 (HTTPS)").tag(VaultSettings.StorageMode.s3)
                    Text("Local fixtures").tag(VaultSettings.StorageMode.local)
                }
                .pickerStyle(.segmented)
            }

            if model.settings.isLocal {
                Section("Local vault") {
                    TextField("Absolute path to vault/", text: $model.settings.localVaultPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Simulator: point at this clone’s fixtures/vault. Writes mutate that tree.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                S3FieldsSection(settings: $model.settings, secretKey: $model.secretKey)
            }

            Section("Vault password") {
                SecureField("Password", text: $model.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section {
                Button {
                    Task { await model.unlock() }
                } label: {
                    if model.phase == .unlocking {
                        ProgressView()
                    } else {
                        Text("Unlock")
                    }
                }
                .disabled(model.phase == .unlocking || model.password.isEmpty)

                Button("Save connection") {
                    model.saveConnection()
                }
            }

            if !model.statusMessage.isEmpty {
                Section("Status") {
                    Text(model.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(statusColor)
                }
            }

            VaultOptionsSection(keyBackupFolder: $keyBackupFolder)
        }
    }
}

struct BrowseView: View {
    @EnvironmentObject private var model: VaultAppModel

    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    @State private var showFileImporter = false
    @State private var showFolderPicker = false
    @State private var pendingDelete: VaultNode?
    @State private var showDeleteConfirm = false

    var body: some View {
        List {
            Section(model.currentPathLabel) {
                if !model.pathStack.isEmpty {
                    Button {
                        Task { await model.goUp() }
                    } label: {
                        Label("..", systemImage: "arrow.up.left")
                    }
                }
                ForEach(model.nodes, id: \.itemId) { node in
                    HStack {
                        Button {
                            Task {
                                if node.kind == .directory {
                                    await model.enterDirectory(node)
                                } else if node.kind == .file {
                                    await model.openFile(node)
                                }
                            }
                        } label: {
                            Label(node.cleartextName, systemImage: icon(for: node))
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button(role: .destructive) {
                            pendingDelete = node
                            showDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.isBusy || model.backupActive)
                        .accessibilityLabel("Delete \(node.cleartextName)")
                    }
                }
            }

            Section("Backup / Sync") {
                Picker("Transfer mode", selection: Binding(
                    get: { model.backupTransferMode },
                    set: { model.setBackupTransferMode($0) }
                )) {
                    Text("Backup").tag(AppPreferences.BackupTransferMode.backup)
                    Text("Sync").tag(AppPreferences.BackupTransferMode.sync)
                }
                .pickerStyle(.segmented)
                .disabled(model.backupActive)

                if model.backupTransferMode == .backup {
                    Text("Backup copies and updates into Backups/<folder>/. It never deletes the on-device source, and it does not remove vault files that are missing locally.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Sync copies and updates, then deletes vault ciphertext under Backups/<folder>/ that is missing from the on-device folder. It never deletes the on-device source.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let warn = model.backupOverlapWarning {
                    Text(warn)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if !model.backupSources.isEmpty {
                    ForEach(model.backupSources) { source in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.displayName)
                                    .font(.body)
                                Text("\(source.path) → \(model.profile.name)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let synced = source.lastFullSyncAt {
                                    Label {
                                        Text("Last full sync \(synced, format: .relative(presentation: .named))")
                                    } icon: {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button(role: .destructive) {
                                model.removeBackupSource(id: source.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .disabled(model.isBusy || model.backupActive)
                            .accessibilityLabel("Remove \(source.displayName)")
                        }
                    }

                    Button {
                        model.backupAllSources()
                    } label: {
                        Label(
                            model.backupTransferMode == .sync ? "Sync all sources" : "Backup all sources",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .disabled(model.isBusy || model.backupActive || !model.isUnlocked)
                }

                Button {
                    showFolderPicker = true
                } label: {
                    Label(
                        model.backupTransferMode == .sync
                            ? "Sync folder into vault…"
                            : "Backup folder into vault…",
                        systemImage: "externaldrive.badge.plus"
                    )
                }
                .disabled(model.isBusy || model.backupActive)
            }

            Section("Actions") {
                Button {
                    newFolderName = ""
                    showCreateFolder = true
                } label: {
                    Label("New folder", systemImage: "folder.badge.plus")
                }
                .disabled(model.isBusy || model.backupActive)

                Button {
                    showFileImporter = true
                } label: {
                    Label("Upload files", systemImage: "doc.badge.plus")
                }
                .disabled(model.isBusy || model.backupActive)

                Button {
                    Task { await model.importShareInbox() }
                } label: {
                    Label("Import shared inbox", systemImage: "square.and.arrow.down")
                }
                .disabled(model.isBusy || model.backupActive)
            }

            if model.backupActive {
                Section(model.backupTransferMode == .sync ? "Sync" : "Backup") {
                    ProgressView(value: Double(model.backupDone), total: Double(max(model.backupTotal, 1))) {
                        Text("\(model.backupDone)/\(model.backupTotal)")
                    }
                    if !model.backupCurrentName.isEmpty {
                        Text(model.backupCurrentName)
                            .font(.caption2)
                            .lineLimit(2)
                            .foregroundStyle(.secondary)
                    }
                    if model.backupTransferMode == .sync && model.backupDeleted > 0 {
                        Text("Removed \(model.backupDeleted) vault-only file(s)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(model.backupTransferMode == .sync ? "Cancel sync" : "Cancel backup", role: .destructive) {
                        model.cancelBackup()
                    }
                }
            }

            if !model.statusMessage.isEmpty {
                Section("Status") {
                    Text(model.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(model.lastError == nil ? Color.secondary : Color.red)
                }
            }
        }
        .alert("New folder", isPresented: $showCreateFolder) {
            TextField("Name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newFolderName
                Task { await model.createFolder(named: name) }
            }
        } message: {
            Text("Creates a Cryptomator directory after remote put succeeds.")
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.cleartextName ?? "item")?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let node = pendingDelete {
                    Task { await model.deleteNode(node) }
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            Text(
                pendingDelete?.kind == .directory
                    ? "Deletes the folder and its contents from the vault (remote)."
                    : "Deletes the file from the vault (remote)."
            )
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await model.uploadFiles(from: urls) }
            case .failure(let error):
                model.statusMessage = "File picker failed: \(error.localizedDescription)"
                model.lastError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            FolderPicker { url in
                showFolderPicker = false
                if let url {
                    model.backupFolder(at: url)
                }
            }
        }
    }

    private func icon(for node: VaultNode) -> String {
        switch node.kind {
        case .directory: return "folder"
        case .file: return "doc"
        case .symlink: return "link"
        }
    }
}

/// UIDocumentPicker for folders (security-scoped) — used for M4 backup.
struct FolderPicker: UIViewControllerRepresentable {
    var onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}
