import PassFortVault
import SwiftUI

/// The File menu's vault items: New Account… ⌘N in place of SwiftUI's New Window (one vault, one
/// window -- and ⌘N was claimed twice), making, opening and renaming vaults, Restore from Backup,
/// and Lock. Each sheet opens on the vault window, brought forward first so it doesn't open behind
/// Settings.
struct VaultFileCommands: Commands {
  let workspace: Workspace

  @Environment(\.openWindow) private var openWindow

  private var model: AppModel { workspace.model }
  private var location: VaultLocationModel { workspace.location }

  var body: some Commands {
    CommandGroup(replacing: .newItem) {
      Button("New Account…") {
        MainWindow.bringForward(openWindow)
        model.showingNewAccount = true
      }
      .keyboardShortcut("n", modifiers: .command)
      .disabled(model.state != .unlocked)
    }
    CommandGroup(after: .newItem) {
      Divider()
      Button("New Vault…") { show(.newVault) }
        .disabled(!workspace.canSwitch)
      Button("Open Vault…") {
        MainWindow.bringForward(openWindow)
        workspace.chooseAndOpen()
      }
      .keyboardShortcut("o", modifiers: .command)
      .disabled(!workspace.canSwitch)
      Menu("Open Recent") {
        ForEach(workspace.otherRecents, id: \.databasePath) { recent in
          Button(title(of: recent)) {
            MainWindow.bringForward(openWindow)
            Task { await workspace.open(recent) }
          }
        }
        Divider()
        Button("Clear Menu") { location.forgetRecents() }
          .disabled(workspace.otherRecents.isEmpty)
      }
      .disabled(!workspace.canSwitch)
      Button("Rename Vault…") {
        MainWindow.bringForward(openWindow)
        workspace.startRename()
      }
      .disabled(!workspace.canRename)
      Button("Show Vault in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([
          VaultPackage.package(ofDatabase: location.databasePath)
            ?? URL(fileURLWithPath: location.databasePath)
        ])
      }
      .disabled(model.state == .needsVault || !location.isUsable)
      Button("Join Synced Vault…") { show(.joinVault) }
        .disabled(!workspace.canSwitch || !model.syncAvailable)
      Divider()
      Button("Restore from Backup…") {
        MainWindow.bringForward(openWindow)
        model.showingRestore = true
      }
      .disabled(!RestoreBackupFlow.isAllowed(model, location))
      Divider()
      Button("Lock") { model.lock() }
        .keyboardShortcut("l", modifiers: .command)
        .disabled(model.state != .unlocked)
    }
  }

  private func title(of recent: RecentVault) -> String {
    let path = VaultLocationModel.shown(recent.databasePath)
    return "\(location.name(ofVaultAt: recent.databasePath)) — \(path)"
  }

  private func show(_ sheet: AppModel.VaultSheet) {
    MainWindow.bringForward(openWindow)
    model.vaultSheet = sheet
  }
}
