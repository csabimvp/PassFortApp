import SwiftUI

/// The File menu's vault items: New Account… ⌘N in place of SwiftUI's New Window (one vault, one
/// window -- and ⌘N was claimed twice), the operations that put another vault in this one's place,
/// Restore from Backup, and Lock. They used to sit in Settings; as commands they read like a document app's
/// New / Open, and Lock's ⌘L shows in a menu. Each sheet opens on the vault window, brought forward
/// first so it doesn't open behind Settings.
struct VaultFileCommands: Commands {
  let model: AppModel
  let location: VaultLocationModel

  @Environment(\.openWindow) private var openWindow

  /// The swaps need the vault open, and the files free to move. Settings ▸ Vault's New Vault…
  /// asks the same.
  static func canReplace(_ model: AppModel, _ location: VaultLocationModel) -> Bool {
    model.state == .unlocked && !location.isBusy && !location.needsRelaunch
  }

  private var canReplace: Bool { Self.canReplace(model, location) }

  /// With no vault to leave, Open uses the chosen one where it is.
  private var canLocate: Bool {
    model.state == .needsVault && !location.isBusy && !location.needsRelaunch
  }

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
        if canLocate {
          MainWindow.bringForward(openWindow)
          location.chooseAndLocate()
        } else {
          show(.openVault)
        }
      }
      .disabled(!canReplace && !canLocate)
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
