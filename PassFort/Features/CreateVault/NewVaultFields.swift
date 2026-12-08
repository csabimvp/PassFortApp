import AppKit
import SwiftUI

/// A new vault's name and the folder its `.pfvault` goes in, for New Vault and Join.
struct NewVaultFields: View {
  @Environment(Workspace.self) private var workspace
  @Binding var name: String
  /// `nil` is where it goes anyway (`VaultLocationModel.newVaultFolder`).
  @Binding var folder: URL?

  var body: some View {
    TextField("Name", text: $name)
    HStack {
      Text(shown)
        .font(.caption).foregroundStyle(.secondary)
        .lineLimit(1).truncationMode(.middle)
        .help(shown)
      Spacer()
      Button("Folder…", action: choose).controlSize(.small)
    }
  }

  private var shown: String {
    VaultFolderLabel.text(for: folder ?? workspace.location.newVaultFolder)
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Choose"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    folder = url
  }
}

/// A vault's folder as shown to a person. The app's own storage is a long container path that
/// means nothing to anyone.
enum VaultFolderLabel {
  static func text(for folder: URL) -> String {
    let path = folder.path(percentEncoded: false)
    if path.contains("/Library/Containers/") { return "App storage" }
    let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    return (trimmed as NSString).abbreviatingWithTildeInPath
  }
}
