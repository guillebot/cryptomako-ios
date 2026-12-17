import SwiftUI
import LocalAuthentication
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
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                Task {
                    await list.retryDeferredClears()
                    await list.importSharedFiles()
                }
                list.sceneBecameActive()
            } else {
                list.sceneLeftForeground()
                if phase == .background {
                    // "Leave no traces when locked": lock and clear those vaults when the app
                    // leaves the foreground. Ask iOS for time to finish the cleanup.
                    let app = UIApplication.shared
                    var taskID = UIBackgroundTaskIdentifier.invalid
                    taskID = app.beginBackgroundTask(withName: "CryptoMako.leaveNoTraces") {
                        if taskID != .invalid { app.endBackgroundTask(taskID) }
                        taskID = .invalid
                    }
                    Task {
                        await list.lockNoTracesVaultsOnBackground()
                        if taskID != .invalid { app.endBackgroundTask(taskID) }
                        taskID = .invalid
                    }
                }
            }
        }
    }
}

// MARK: - Vault list

struct VaultListView: View {
    @EnvironmentObject private var list: VaultListModel
    @State private var showAddVault = false
    @State private var showSettings = false
    @State private var confirmStartOver = false
    @State private var confirmLockAll = false

    var body: some View {
        List {
            if let unreadable = list.unreadableStore {
                Section {
                    Text(unreadable.localizedDescription)
                        .font(.footnote)
                    Button("Try Again") { list.retryUnreadableStore() }
                    Button("Start Over…", role: .destructive) { confirmStartOver = true }
                } header: {
                    Text("Vault List Can't Be Read")
                } footer: {
                    Text("Start Over keeps the copy and creates a new, empty vault list. You can then add your vaults again; nothing in the buckets changes.")
                }
            }
            if let notice = list.deferredClearNotice {
                Section {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if let problem = list.startupError {
                Section {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if list.vaults.isEmpty && list.unreadableStore == nil {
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
                Text("Each vault appears in the Files app after it unlocks. A change counts as saved only once it's stored in the bucket. When you share files to CryptoMako, you choose the vault they go to.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .toolbar {
            if list.vaults.count > 1 {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Lock All") {
                        if list.unlockedNoTracesVaults.isEmpty {
                            Task { await list.lockAll() }
                        } else {
                            confirmLockAll = true
                        }
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 16) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    Button {
                        showAddVault = true
                    } label: {
                        Label("Add Vault", systemImage: "plus")
                    }
                    .disabled(list.unreadableStore != nil)
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showAddVault) {
            AddVaultView()
        }
        .confirmationDialog(LeaveNoTracesText.confirmTitle(vaultName: list.unlockedNoTracesVaults.map(\.profile.name).joined(separator: "”, “")), isPresented: $confirmLockAll, titleVisibility: .visible) {
            Button(LeaveNoTracesText.confirmButton, role: .destructive) {
                Task { await list.lockAll() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let names = list.unlockedNoTracesVaults.map { "“\($0.profile.name)”" }.joined(separator: ", ")
            Text("\(names) \(list.unlockedNoTracesVaults.count == 1 ? "has" : "have") “Leave no traces when locked” on. Downloaded and cached files for \(list.unlockedNoTracesVaults.count == 1 ? "this vault" : "these vaults") on this device will be deleted, including copies in the Files app. If some changes aren't saved to the bucket yet, those copies stay until they are. Nothing in the bucket is deleted.")
        }
        .confirmationDialog("Start over with a new vault list?", isPresented: $confirmStartOver, titleVisibility: .visible) {
            Button("Start Over", role: .destructive) { list.startOverAfterUnreadableStore() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The unreadable file stays saved as a copy. Vaults you had will need to be added again.")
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
                    Text("\(vault.backupTransferMode == .sync ? "Syncing" : "Backing up") \(vault.backupDone) of \(vault.backupTotal)")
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
    @State private var confirmLockAndClear = false
    @State private var pendingCount: Int?
    @State private var waitingForUploads = false
    @State private var sharedVault: SharedVault?

    /// Manual Lock with "Leave no traces when locked": confirm (lists what is erased),
    /// then wait up to 45 s for uploads. If changes are still pending, ask: Keep Waiting,
    /// Lock Without Erasing, or Cancel.
    private func lockAfterConfirmation() async {
        waitingForUploads = true
        model.statusMessage = "Locking: waiting for uploads to finish…"
        let done = await model.waitForUploads()
        waitingForUploads = false
        if done {
            await model.lock()
        } else {
            model.statusMessage = "Some changes haven't finished uploading."
            pendingCount = await model.pendingChangeCount()
        }
    }

    private func keepWaiting() async {
        waitingForUploads = true
        model.statusMessage = "Waiting for uploads to finish…"
        while await model.pendingChangeCount() > 0 {
            try? await Task.sleep(for: .seconds(2))
            if !model.isUnlocked { waitingForUploads = false; return }
        }
        waitingForUploads = false
        await model.lock()
    }

    /// Share Vault: Face ID / Touch ID / passcode first; the vault must be unlocked.
    private func openShareVault() async {
        guard model.isUnlocked else { return }
        let result = await DeviceOwnerCheck.authenticate(reason: "Show the secret key and password for \"\(model.profile.name)\"")
        switch result {
        case .success:
            guard model.isUnlocked else { return }
            guard !model.secretKey.isEmpty, !model.password.isEmpty else {
                model.statusMessage = "Share Vault needs the secret access key and vault password saved in this vault's connection."
                return
            }
            sharedVault = SharedVault(payload: VaultSharePayload(
                name: model.profile.name,
                settings: model.profile.settings,
                secretKey: model.secretKey,
                password: model.password
            ))
        case .failure(let error):
            if let la = error as? LAError, la.code == .userCancel || la.code == .appCancel || la.code == .systemCancel { return }
            model.statusMessage = "Share Vault: \(error.localizedDescription)"
        }
    }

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
        .confirmationDialog(LeaveNoTracesText.confirmTitle(vaultName: model.profile.name), isPresented: $confirmLockAndClear, titleVisibility: .visible) {
            Button(LeaveNoTracesText.confirmButton, role: .destructive) {
                Task { await lockAfterConfirmation() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(LeaveNoTracesText.confirmMessage)
        }
        .alert(
            LeaveNoTracesText.pendingTitle(count: pendingCount ?? 0, vaultName: model.profile.name),
            isPresented: Binding(get: { pendingCount != nil }, set: { if !$0 { pendingCount = nil } })
        ) {
            Button(LeaveNoTracesText.keepWaiting) { Task { await keepWaiting() } }
            Button(LeaveNoTracesText.lockWithoutErasing) { Task { await model.lockWithoutErasing() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(LeaveNoTracesText.pendingMessage)
        }
        .toolbar {
            if case .browsing = model.phase {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { keyBackupFolder = await model.backupVaultKey() }
                        } label: {
                            Label("Back Up Vault Key…", systemImage: "key")
                        }
                        if !model.profile.settings.isLocal {
                            Button {
                                Task { await openShareVault() }
                            } label: {
                                Label("Share Vault…", systemImage: "qrcode")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Lock") {
                        if model.leavesNoTraces {
                            confirmLockAndClear = true
                        } else {
                            Task { await model.lock() }
                        }
                    }
                }
            }
        }
        .sheet(item: $sharedVault) { shared in
            ShareVaultView(payload: shared.payload)
        }
        .onChange(of: model.isUnlocked) { _, unlocked in
            // Share Vault closes when the vault locks.
            if !unlocked { sharedVault = nil }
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
    @State private var showFilesName = false
    @State private var newFilesName = ""

    var body: some View {
        Section {
            Toggle("Unlock when the app opens", isOn: Binding(
                get: { model.settings.autoReconnect },
                set: { model.setUnlockOnLaunch($0) }
            ))
            Toggle("Keep in Files after CryptoMako closes", isOn: Binding(
                get: { model.profile.staysInFilesWhenAppCloses },
                set: { model.setKeepInFiles($0) }
            ))
            .disabled(model.leavesNoTraces)
            if model.leavesNoTraces {
                Text(LeaveNoTracesText.keepInFilesDisabledNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Toggle(LeaveNoTracesText.settingLabel, isOn: Binding(
                get: { model.leavesNoTraces },
                set: { model.setLeaveNoTraces($0) }
            ))
            Button {
                newFilesName = model.profile.finderName ?? ""
                showFilesName = true
            } label: {
                LabeledContent {
                    Text(model.profile.filesName).foregroundStyle(.secondary)
                } label: {
                    Label("Name in Files…", systemImage: "folder")
                }
            }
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
            Text("\(LeaveNoTracesText.settingLabel): \(LeaveNoTracesText.settingHelp)\n\nLocking removes this vault from the Files app, and iOS deletes its downloaded copies. Unlocking adds it back. With Keep in Files off, the Files app can open this vault only after you unlock it here since the device last restarted. Back Up Vault Key copies the two key files without decrypting them and works while locked.")
        }
        .alert("Rename Vault", isPresented: $showRename) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = newName
                Task {
                    if let problem = await model.rename(to: name) {
                        model.statusMessage = "Couldn't rename: \(problem)"
                        model.lastError = problem
                    }
                }
            }
        } message: {
            Text(model.profile.finderName == nil ? "The name in Files changes too." : "The name in Files stays “\(model.profile.filesName)”.")
        }
        .alert("Name in Files", isPresented: $showFilesName) {
            TextField(VaultProfile.defaultFilesName(vaultName: model.profile.name, legacy: model.profile.usesLegacyStorage), text: $newFilesName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = newFilesName
                Task {
                    if let problem = await model.setFilesName(name) {
                        model.statusMessage = "Couldn't change the name in Files: \(problem)"
                        model.lastError = problem
                    }
                }
            }
        } message: {
            Text("Leave empty for the default. Only the name shown in Files changes.")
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
                        model.statusMessage = "Couldn't remove the vault: \(error.localizedDescription)"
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
    @State private var showScanner = false
    @State private var importNotice: [String]?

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
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan Vault QR", systemImage: "qrcode.viewfinder")
                    }
                    .disabled(working)
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in pasteVaultCode(strings.first ?? "") }
                    }
                    .labelStyle(.titleAndIcon)
                    .disabled(working)
                    if let importNotice {
                        ForEach(importNotice, id: \.self) { line in
                            Text(line).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Shared Vault")
                } footer: {
                    Text("Scan the QR code from Share Vault on another device, or paste its vault code. The form is filled in; check it, then tap Add.")
                }

                Section {
                    Picker("Action", selection: $mode) {
                        Text("Open Existing Vault").tag(Mode.open)
                        Text("Create New Vault").tag(Mode.create)
                    }
                    .pickerStyle(.segmented)
                    #if DEBUG
                    Picker("Storage", selection: $settings.storageMode) {
                        Text("S3").tag(VaultSettings.StorageMode.s3)
                        Text("Local folder (testing)").tag(VaultSettings.StorageMode.local)
                    }
                    .pickerStyle(.segmented)
                    #endif
                }

                if settings.isLocal {
                    Section("Local Vault (Testing)") {
                        TextField("Path to the vault folder", text: $settings.localVaultPath)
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
            .sheet(isPresented: $showScanner) {
                ScanVaultQRView { payload in apply(payload) }
            }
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

    /// Pre-fills the form from a shared vault. Always a new vault entry; a taken name gets " 2".
    private func apply(_ payload: VaultSharePayload) {
        mode = .open
        settings = payload.settings
        secretKey = payload.secretAccessKey
        password = payload.vaultPassword
        confirm = ""
        name = payload.importName(others: list.names(except: nil))
        nameEdited = true
        error = nil
        importNotice = ["Filled in from a shared vault. Check the details, then tap Add."] + payload.importNotes
    }

    private func pasteVaultCode(_ text: String) {
        do {
            apply(try VaultSharePayload.decode(text))
        } catch {
            importNotice = nil
            self.error = error.localizedDescription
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
            HintedField(label: "Endpoint URL", prompt: "https://s3.example.com", text: $settings.endpoint,
                        hint: "Your provider's S3 API address (not its web console), without the bucket name.", keyboard: .URL)
            HintedField(label: "Region", prompt: "us-east-1", text: $settings.region,
                        hint: "us-east-1 if your provider doesn't name one (Cloudflare R2: auto).")
            HintedField(label: "Bucket", prompt: "my-bucket", text: $settings.bucket)
            HintedField(label: "Prefix (optional folder inside the bucket)", prompt: "Leave empty for the bucket root", text: $settings.prefix)
            HintedField(label: "Access key ID", prompt: "AKIA…", text: $settings.accessKey)
            HintedField(label: "Secret access key", prompt: "Required", text: $secretKey,
                        hint: "Shown once when the access key was created.", secure: true)
        } header: {
            Text("S3 Connection")
        } footer: {
            Text("The endpoint URL must start with https://. The prefix is the folder that holds vault.cryptomator.")
        }
    }
}

/// A labeled form field with an optional hint under it (macOS 1.2.6 labels).
struct HintedField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    var hint: String? = nil
    var secure = false
    var keyboard: UIKeyboardType = .default

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.subheadline.weight(.medium))
            Group {
                if secure {
                    SecureField(prompt, text: $text)
                } else {
                    TextField(prompt, text: $text)
                        .keyboardType(keyboard)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel(label)
            if let hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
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
            #if DEBUG
            Section("Storage") {
                Picker("Mode", selection: $model.settings.storageMode) {
                    Text("S3").tag(VaultSettings.StorageMode.s3)
                    Text("Local folder (testing)").tag(VaultSettings.StorageMode.local)
                }
                .pickerStyle(.segmented)
            }
            #endif

            if model.settings.isLocal {
                Section("Local Vault (Testing)") {
                    TextField("Path to the vault folder", text: $model.settings.localVaultPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    #if DEBUG
                    Text("Testing only: a vault folder on this device, e.g. the repo's fixtures/vault in Simulator. Changes are written to it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    #endif
                }
            } else {
                S3FieldsSection(settings: $model.settings, secretKey: $model.secretKey)
            }

            Section("Vault Password") {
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

                Button("Save Connection") {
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
    @State private var deleteIsPermanent = false
    @State private var showEmptyTrashConfirm = false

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
                            Task {
                                deleteIsPermanent = await model.deleteIsPermanent(node)
                                showDeleteConfirm = true
                            }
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

            TrashSection(showEmptyTrashConfirm: $showEmptyTrashConfirm)

            Section("Backup / Sync") {
                Picker("Transfer mode", selection: Binding(
                    get: { model.backupTransferMode },
                    set: { model.setBackupTransferMode($0) }
                )) {
                    Text("Back Up").tag(AppPreferences.BackupTransferMode.backup)
                    Text("Sync").tag(AppPreferences.BackupTransferMode.sync)
                }
                .pickerStyle(.segmented)
                .disabled(model.backupActive)

                if model.backupTransferMode == .backup {
                    Text("Back Up copies new and changed files into Backups/<folder>/ in the vault. It never deletes anything on this device or in the vault.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Sync copies new and changed files, then removes files from Backups/<folder>/ in the vault that are no longer in the folder on this device. It never deletes anything on this device.")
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
                            model.backupTransferMode == .sync ? "Sync All Folders" : "Back Up All Folders",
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
                            ? "Sync a Folder…"
                            : "Back Up a Folder…",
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
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .disabled(model.isBusy || model.backupActive)

                Button {
                    showFileImporter = true
                } label: {
                    Label("Upload Files…", systemImage: "doc.badge.plus")
                }
                .disabled(model.isBusy || model.backupActive)

                Button {
                    Task { await model.importShareInbox(includeUnassigned: true) }
                } label: {
                    Label("Import Shared Files", systemImage: "square.and.arrow.down")
                }
                .disabled(model.isBusy || model.backupActive)
            }

            if model.backupActive {
                Section(model.backupTransferMode == .sync ? "Sync" : "Back Up") {
                    ProgressView(value: Double(model.backupDone), total: Double(max(model.backupTotal, 1))) {
                        Text("\(model.backupDone) of \(model.backupTotal)")
                    }
                    if !model.backupCurrentName.isEmpty {
                        Text(model.backupCurrentName)
                            .font(.caption2)
                            .lineLimit(2)
                            .foregroundStyle(.secondary)
                    }
                    if model.backupUnchanged > 0 {
                        Text(model.backupUnchanged == 1 ? "1 file unchanged" : "\(model.backupUnchanged) files unchanged")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if model.backupTransferMode == .sync && model.backupDeleted > 0 {
                        Text(model.backupDeleted == 1 ? "Removed 1 file from the vault" : "Removed \(model.backupDeleted) files from the vault")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(model.backupTransferMode == .sync ? "Cancel Sync" : "Cancel Backup", role: .destructive) {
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
        .alert("New Folder", isPresented: $showCreateFolder) {
            TextField("Name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newFolderName
                Task { await model.createFolder(named: name) }
            }
        } message: {
            Text("The folder appears once it's saved to the bucket.")
        }
        .confirmationDialog(
            deleteIsPermanent
                ? "Delete permanently?"
                : "Move \(pendingDelete?.cleartextName ?? "item") to \(VaultSession.trashFolderName)?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button(deleteIsPermanent ? "Delete Permanently" : "Move to Trash", role: .destructive) {
                if let node = pendingDelete {
                    Task { await model.deleteNode(node) }
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            if deleteIsPermanent {
                Text(
                    (pendingDelete.map { "“\($0.cleartextName)” " } ?? "")
                        + (pendingDelete?.kind == .directory
                            ? "and everything in it will be deleted from the vault in the bucket. This can't be undone."
                            : "will be deleted from the vault in the bucket. This can't be undone.")
                )
            } else {
                Text("It's moved to “\(VaultSession.trashFolderName)” in this vault, the same folder CryptoMako on Mac uses. Nothing is deleted from the bucket. To restore it, move it out of that folder.")
            }
        }
        .confirmationDialog(
            "Empty \(VaultSession.trashFolderName)?",
            isPresented: $showEmptyTrashConfirm,
            titleVisibility: .visible
        ) {
            Button("Empty Trash", role: .destructive) {
                Task { await model.emptyTrash() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Everything in “\(VaultSession.trashFolderName)” is deleted from the vault in the bucket. This can't be undone.")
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
                model.statusMessage = "Couldn't open the files: \(error.localizedDescription)"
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

/// "Empty Trash" action, shown in the vault root (when the trash folder exists) and
/// anywhere inside the trash.
private struct TrashSection: View {
    @EnvironmentObject private var model: VaultAppModel
    @Binding var showEmptyTrashConfirm: Bool
    @State private var visible = false

    var body: some View {
        Group {
            if visible {
                Section {
                    Button(role: .destructive) {
                        showEmptyTrashConfirm = true
                    } label: {
                        Label("Empty Trash", systemImage: "trash.slash")
                    }
                    .disabled(model.isBusy || model.backupActive)
                } footer: {
                    Text("Deleted items go to “\(VaultSession.trashFolderName)” at the top of the vault. Deleting them from there removes them from the bucket. The trash is never emptied automatically.")
                }
            }
        }
        .task(id: model.pathStack.map(\.dirId)) { await update() }
        .onChange(of: model.nodes.map(\.itemId)) { _, _ in Task { await update() } }
    }

    private func update() async {
        if model.pathStack.isEmpty {
            visible = model.nodes.contains { $0.kind == .directory && $0.cleartextName == VaultSession.trashFolderName }
        } else {
            visible = model.pathStack.first?.name == VaultSession.trashFolderName
        }
    }
}
