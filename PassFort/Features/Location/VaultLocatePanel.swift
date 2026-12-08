import AppKit

extension VaultLocationModel {
  /// Ask for the folder an existing vault is in, and use it where it is.
  func chooseAndLocate() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Open Vault"
    panel.message = "Choose the folder your vault file is in. PassFort uses it where it is."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    locate(in: url)
  }
}
