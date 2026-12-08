import AppKit
import PassFortVault

extension Workspace {
  /// A recent vault as a menu names it.
  func menuTitle(of recent: RecentVault) -> String {
    let path = VaultLocationModel.shown(recent.databasePath)
    return "\(location.name(ofVaultAt: recent.databasePath)) — \(path)"
  }

  func showVaultInFinder() {
    NSWorkspace.shared.activateFileViewerSelecting([
      VaultPackage.package(ofDatabase: location.databasePath)
        ?? URL(fileURLWithPath: location.databasePath)
    ])
  }

  /// Ask for a vault -- a `.pfvault`, or the folder an older one is in -- and use it where it is.
  func chooseAndOpen() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true  // a package counts as a file
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Open Vault"
    panel.message = "Choose your vault, or the folder it is in. PassFort uses it where it is."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { await open(folder: url) }
  }

  /// Rename the vault, asking first for its folder if the app only holds the package.
  func startRename() {
    guard canRename else { return }
    if location.needsFolderAccess {
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.directoryURL = URL(fileURLWithPath: location.databasePath)
        .deletingLastPathComponent().deletingLastPathComponent()
      panel.prompt = "Allow"
      panel.message = "Allow access to the vault's folder to rename it."
      guard panel.runModal() == .OK, let url = panel.url, grant(folder: url) else { return }
    }
    isRenaming = true
  }
}
