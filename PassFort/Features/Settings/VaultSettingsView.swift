import AppKit
import PassFortVault
import SwiftUI

/// Settings ▸ Vault: the open vault's name and place, the command that points the CLI at it, and
/// how it is unlocked. Making and opening vaults is the File menu's.
struct VaultSettingsView: View {
  @Environment(AppModel.self) private var model
  @Environment(Workspace.self) private var workspace
  @Environment(\.openWindow) private var openWindow
  @State private var pendingFolder: URL?
  @State private var changingPassword = false

  private var location: VaultLocationModel { workspace.location }
  private var unlocked: Bool { model.state == .unlocked }

  var body: some View {
    Form {
      Section("Vault") {
        LabeledContent("Name") {
          HStack {
            Text(location.displayName)
            Button("Rename…") {
              MainWindow.bringForward(openWindow)  // the prompt is on the vault window
              workspace.startRename()
            }
            .disabled(!workspace.canRename)
          }
        }
        LabeledContent("Location") {
          HStack {
            Text(folderLabel)
              .lineLimit(1).truncationMode(.middle)
              .textSelection(.enabled)
              .help(location.displayPath)
            Button("Show", action: showInFinder)
            Button("Move…", action: chooseFolder).disabled(!workspace.canMove)
          }
        }
        LabeledContent("Command line") {
          Button("Copy Command") { Pasteboard.copy(command) }
            .disabled(!location.isCustom)  // the CLI can't reach the app's own storage
            .help(location.isCustom ? command : "Move the vault out of app storage first.")
        }
        if case .failed(let message) = location.step {
          Label(message, systemImage: "xmark.octagon").foregroundStyle(Palette.danger)
        }
      }

      Section("Security") {
        if !unlocked { LockedRow() }
        LabeledContent("Master password") {
          Button("Change…") { changingPassword = true }.disabled(!unlocked)
        }
        LabeledContent("Recovery key") { RotateRecoveryKeyButton() }
      }
    }
    .settingsTab()
    .sheet(isPresented: $changingPassword) { ChangePasswordView().environment(model) }
    .alert(
      "Move vault?",
      isPresented: Binding(get: { pendingFolder != nil }, set: { if !$0 { pendingFolder = nil } }),
      presenting: pendingFolder
    ) { folder in
      Button("Move") {
        pendingFolder = nil
        MainWindow.bringForward(openWindow)
        Task { await workspace.move(to: folder) }
      }
      Button("Cancel", role: .cancel) { pendingFolder = nil }
    } message: { folder in
      Text("To “\(folder.lastPathComponent)”. The command line will need the new path.")
    }
  }

  private var folderLabel: String {
    let database = URL(fileURLWithPath: location.databasePath)
    let item = VaultPackage.package(ofDatabase: location.databasePath) ?? database
    return VaultFolderLabel.text(for: item.deletingLastPathComponent())
  }

  /// `passfort-cli vault add` for this vault, under its name made safe for the CLI.
  private var command: String {
    VaultCommand.add(
      name: location.displayName, path: VaultPackage.displayPath(location.databasePath))
  }

  private func showInFinder() {
    NSWorkspace.shared.activateFileViewerSelecting([
      URL(fileURLWithPath: VaultPackage.displayPath(location.databasePath))
    ])
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Choose"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    pendingFolder = url
  }
}

/// The command that points the CLI at a vault: the app's sandbox can't write the CLI's settings.
enum VaultCommand {
  static func add(name: String, path: String) -> String {
    var slug = name.lowercased()
      .split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }
      .joined(separator: "-")
    if slug.isEmpty { slug = "vault" }
    let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "passfort-cli vault add \(slug) \(quoted) --replace --default"
  }
}

/// A Settings section's "the vault is locked" row.
struct LockedRow: View {
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    LabeledContent {
      Button("Unlock…") { MainWindow.bringForward(openWindow) }
    } label: {
      Label("Locked", systemImage: "lock.fill")
    }
  }
}
