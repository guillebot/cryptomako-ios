import CryptoMakoShared
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var logLevel: LogLevel = AppPreferences.load().logLevel
    @State private var isExportingLogs = false
    @State private var exportedLogURL: URL?
    @State private var exportError: String?

    private var loggingEnabled: Binding<Bool> {
        Binding(
            get: { logLevel != .off },
            set: { enabled in
                setLogLevel(enabled ? .warning : .off)
            }
        )
    }

    private var pickerLevel: Binding<LogLevel> {
        Binding(
            get: { logLevel == .off ? .warning : logLevel },
            set: { newLevel in
                setLogLevel(newLevel)
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Write diagnostic logs", isOn: loggingEnabled)

                    Picker("Level", selection: pickerLevel) {
                        ForEach(LogLevel.selectable, id: \.self) { level in
                            Text(level.title).tag(level)
                        }
                    }
                    .disabled(logLevel == .off)

                    Button {
                        exportLogs()
                    } label: {
                        HStack {
                            Label("Export Logs…", systemImage: "square.and.arrow.up")
                            if isExportingLogs {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExportingLogs)

                    if let exportError {
                        Text(exportError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Logging")
                } footer: {
                    Text("Applies to the app and the Files extension within a few seconds. Logs never include file names, paths, passwords, or keys. Export Logs saves recent logs from the app; for Files extension logs too, use Console.app on a Mac or a device sysdiagnose.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: Binding(
                get: { exportedLogURL != nil },
                set: { if !$0 { cleanupExportedFile() } }
            )) {
                if let url = exportedLogURL {
                    ExportPicker(urls: [url]) { _ in
                        cleanupExportedFile()
                    }
                }
            }
        }
    }

    private func setLogLevel(_ newLevel: LogLevel) {
        logLevel = newLevel
        var prefs = AppPreferences.load()
        prefs.logLevel = newLevel
        try? prefs.save()
    }

    private func exportLogs() {
        isExportingLogs = true
        exportError = nil
        Task.detached(priority: .userInitiated) {
            do {
                let url = try LogExporter.exportRecentLogs()
                await MainActor.run {
                    self.exportedLogURL = url
                    self.isExportingLogs = false
                }
            } catch {
                await MainActor.run {
                    self.exportError = "Could not export logs: \(error.localizedDescription)"
                    self.isExportingLogs = false
                }
            }
        }
    }

    private func cleanupExportedFile() {
        if let url = exportedLogURL {
            try? FileManager.default.removeItem(at: url)
        }
        exportedLogURL = nil
    }
}
