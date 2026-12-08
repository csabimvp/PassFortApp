import SwiftUI

/// File ▸ Rename Vault…: the new name for the vault's `.pfvault`.
struct RenameVaultPrompt: ViewModifier {
  let workspace: Workspace
  @State private var name = ""

  func body(content: Content) -> some View {
    content
      .alert(
        "Rename Vault",
        isPresented: Binding(
          get: { workspace.isRenaming }, set: { workspace.isRenaming = $0 })
      ) {
        TextField("Name", text: $name)
        Button("Rename") {
          let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
          Task { await workspace.rename(to: chosen) }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("The vault locks while it is renamed.")
      }
      .onChange(of: workspace.isRenaming) { _, isRenaming in
        if isRenaming { name = workspace.location.displayName }
      }
  }
}
