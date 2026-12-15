import UIKit
import UniformTypeIdentifiers
import CryptoMakoShared

/// Stages shared files into the App Group inbox for the vault the user picks, then
/// finishes. The app imports them into that vault the next time it's unlocked there.
final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    /// Vault the files are for (nil only when no vault list exists yet).
    private var target: VaultProfile?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.text = "Preparing…"
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        chooseVaultThenProcess()
    }

    private func chooseVaultThenProcess() {
        let profiles = VaultProfilesStore.load()?.profiles ?? []
        if profiles.isEmpty, VaultProfilesStore.load() != nil {
            statusLabel.text = "Add a vault in CryptoMako first."
            finish(after: 1_500_000_000)
            return
        }
        if profiles.count <= 1 {
            target = profiles.first
            Task { await processAndFinish() }
            return
        }
        let sheet = UIAlertController(title: "Save to Which Vault?", message: "The files are encrypted and uploaded the next time you open CryptoMako with that vault unlocked.", preferredStyle: .actionSheet)
        for profile in profiles {
            sheet.addAction(UIAlertAction(title: profile.name, style: .default) { [weak self] _ in
                self?.target = profile
                Task { await self?.processAndFinish() }
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        })
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        DispatchQueue.main.async { self.present(sheet, animated: true) }
    }

    private func finish(after nanoseconds: UInt64) {
        Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    private func processAndFinish() async {
        var count = 0
        if let items = extensionContext?.inputItems as? [NSExtensionItem] {
            for item in items {
                guard let providers = item.attachments else { continue }
                for provider in providers {
                    if await stage(provider: provider) {
                        count += 1
                    }
                }
            }
        }
        let vaultName = target?.name
        await MainActor.run {
            if count == 0 {
                statusLabel.text = "Nothing to share."
            } else {
                let files = count == 1 ? "1 file" : "\(count) files"
                let place = vaultName.map { " for “\($0)”" } ?? ""
                statusLabel.text = "Added \(files)\(place).\nThey're encrypted and uploaded the next time you open CryptoMako with this vault unlocked."
            }
        }
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func stage(provider: NSItemProvider) async -> Bool {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await loadFileURL(from: provider)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            return await loadData(from: provider, type: UTType.image.identifier, defaultName: "shared.jpg")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            if await loadFileURL(from: provider) { return true }
            return await loadData(from: provider, type: UTType.movie.identifier, defaultName: "shared.mov")
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            return await loadText(from: provider)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            return await loadData(from: provider, type: UTType.data.identifier, defaultName: "shared.bin")
        }
        return false
    }

    private func loadFileURL(from provider: NSItemProvider) async -> Bool {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let u = item as? URL {
                    url = u
                } else if let data = item as? Data, let s = String(data: data, encoding: .utf8) {
                    url = URL(string: s)
                } else {
                    url = nil
                }
                var ok = false
                if let url {
                    ok = (try? ShareInbox.stage(fileAt: url, vaultID: self.target?.id)) != nil
                }
                cont.resume(returning: ok)
            }
        }
    }

    private func loadData(from provider: NSItemProvider, type: String, defaultName: String) async -> Bool {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                var ok = false
                if let url = item as? URL {
                    ok = (try? ShareInbox.stage(fileAt: url, vaultID: self.target?.id)) != nil
                } else if let data = item as? Data {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(defaultName)
                    try? data.write(to: tmp)
                    ok = (try? ShareInbox.stage(fileAt: tmp, preferredName: defaultName, vaultID: self.target?.id)) != nil
                    try? FileManager.default.removeItem(at: tmp)
                } else if let img = item as? UIImage, let data = img.jpegData(compressionQuality: 0.92) {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shared.jpg")
                    try? data.write(to: tmp)
                    ok = (try? ShareInbox.stage(fileAt: tmp, preferredName: "shared.jpg", vaultID: self.target?.id)) != nil
                    try? FileManager.default.removeItem(at: tmp)
                }
                cont.resume(returning: ok)
            }
        }
    }

    private func loadText(from provider: NSItemProvider) async -> Bool {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                var ok = false
                if let text = item as? String {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shared.txt")
                    try? Data(text.utf8).write(to: tmp)
                    ok = (try? ShareInbox.stage(fileAt: tmp, preferredName: "shared.txt", vaultID: self.target?.id)) != nil
                    try? FileManager.default.removeItem(at: tmp)
                }
                cont.resume(returning: ok)
            }
        }
    }
}
