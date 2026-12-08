import AppKit
import SwiftUI

/// Backups to a folder, for every vault. Works while locked: a backup copies the sealed file and
/// needs no key. Restoring is File ▸ Restore from Backup….
struct BackupSection: View {
  @Environment(BackupModel.self) private var backup
  @AppStorage(BackupModel.Keys.onLock) private var backsUpOnLock = true
  @AppStorage(BackupModel.Keys.keep) private var keep = BackupModel.defaultKeep
  @State private var pickerError: String?

  var body: some View {
    Section("Backup") {
      LabeledContent("Folder") {
        HStack {
          if backup.hasFolder {
            Text(backup.folderName ?? "")
              .lineLimit(1).truncationMode(.middle)
              .help(backup.folderURL?.path(percentEncoded: false) ?? "")
            Button("Show", action: showFolder)
            Button("Change…", action: chooseFolder)
            Button("Remove") { backup.removeFolder() }
          } else {
            Button("Choose…", action: chooseFolder)
          }
        }
      }
      if let pickerError {
        Label(pickerError, systemImage: "xmark.octagon").foregroundStyle(Palette.danger)
      }
      if backup.hasFolder {
        LabeledContent("Last backup") {
          HStack {
            lastBackup
            if backup.isRunning { ProgressView().controlSize(.small) }
            Button("Back Up Now") { Task { await backup.backUpNow() } }
              .disabled(backup.isRunning)
          }
        }
        Toggle("Back up on lock", isOn: $backsUpOnLock)
        Picker("Keep", selection: $keep) {
          ForEach([1, 5, 10, 30], id: \.self) { Text("\($0)").tag($0) }
        }
      }
    }
    .task { await backup.refreshCount() }
  }

  // MARK: - Status

  @ViewBuilder
  private var lastBackup: some View {
    switch backup.status {
    case .idle:
      Text("Never")
    case .running:
      Text("Running")
    case .succeeded(let date, _):
      TimelineView(.periodic(from: .now, by: 60)) { context in
        Text(Self.summary(of: date, count: backup.backupCount, now: context.date))
      }
    case .failed(let message):
      Label("Failed", systemImage: "exclamationmark.triangle")
        .foregroundStyle(Palette.warning)
        .help(message)
    }
  }

  /// "2 hours ago · 8 kept".
  static func summary(of date: Date, count: Int?, now: Date) -> String {
    let when =
      now.timeIntervalSince(date) < 60
      ? "Just now" : date.formatted(.relative(presentation: .named, unitsStyle: .wide))
    guard let count else { return when }
    return "\(when) · \(count) kept"
  }

  // MARK: - Folder

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Choose"
    guard panel.runModal() == .OK, let url = panel.url else { return }

    do {
      try backup.setFolder(url)
      pickerError = nil
      Task { await backup.refreshCount() }
    } catch {
      pickerError = "Couldn't remember that folder: \(error.localizedDescription)"
    }
  }

  /// The folder is a security-scoped bookmark; Finder is handed it while access is held.
  private func showFolder() {
    Task {
      guard let url = await backup.reachableFolder() else {
        pickerError = AppError.backupDestinationUnavailable(backup.folderName ?? "").message
        return
      }
      pickerError = nil
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      NSWorkspace.shared.open(url)
    }
  }
}
