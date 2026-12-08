import SwiftUI

/// The File menu's vault items: New Account… ⌘N in place of SwiftUI's New Window (one vault, one
/// window -- and ⌘N was claimed twice), Open and Open Recent (which use a vault where it is), the
/// operations that put another vault in this one's place, Restore from Backup, and Lock. Each sheet
/// opens on the vault window, brought forward first so it doesn't open behind Settings.
struct VaultFileCommands: Commands {
  let workspace: Workspace

  @Environment(\.openWindow) private var openWindow

  private var model: AppModel { workspace.model }
  private var location: VaultLocationModel { workspace.location }

  /// The swaps need the vault open, and the files free to move. Settings ▸ Vault's New Vault…
  /// asks the same.
  static func canReplace(_ model: AppModel, _ location: VaultLocationModel) -> Bool {
    model.state == .unlocked && !location.isBusy && !location.needsRelaunch
  }

  private var canReplace: Bool { Self.canReplace(model, location) }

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
        .disabled(!canReplace)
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
      Button("Replace with a Vault File…") { show(.openVault) }
        .disabled(!canReplace)
      Button("Join Synced Vault…") { show(.joinVault) }
        .disabled(!canReplace || !model.syncAvailable)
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
    let path = (recent.databasePath as NSString).abbreviatingWithTildeInPath
    return "\(location.name(ofVaultAt: recent.databasePath)) — \(path)"
  }

  private func show(_ sheet: AppModel.VaultSheet) {
    Self.show(sheet, model, openWindow)
  }

  /// Open one of the sheets on the vault window, brought forward first -- from the menu, or from
  /// Settings. Never on the Settings window: a new vault's recovery key appears in the vault
  /// window, which must not be left behind Settings.
  static func show(_ sheet: AppModel.VaultSheet, _ model: AppModel, _ openWindow: OpenWindowAction) {
    MainWindow.bringForward(openWindow)
    model.vaultSheet = sheet
  }
}
