import SwiftUI

/// The `.needsVault` screen when there *was* a vault here (moved or deleted outside PassFort).
/// Finding it comes first; creating another takes a confirmation.
struct VaultMissingView: View {
  @Environment(AppModel.self) private var model
  @Environment(VaultLocationModel.self) private var location
  @Environment(Workspace.self) private var workspace
  @State private var confirmingNew = false

  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "questionmark.folder")
        .font(.largeTitle).foregroundStyle(.secondary)
      Text("Your vault isn't where it was").font(.title2).bold()
      Text("PassFort can't find a vault at:")
      Text(location.displayPath)
        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
        .textSelection(.enabled)
        .multilineTextAlignment(.center)
      if let log = location.leftoverLogName {
        Label(
          "Recent changes are still in “\(log)” there. Move that file next to your vault before "
            + "you open it.",
          systemImage: "exclamationmark.triangle"
        )
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        Button("Try Again") {
          location.refreshVaultPresence()
          model.reloadAfterRestore()
        }
        Button("Locate Vault…") { workspace.chooseAndOpen() }
          .keyboardShortcut(.defaultAction)
      }

      if case .failed(let message) = location.step {
        Label(message, systemImage: "xmark.octagon").font(.callout).foregroundStyle(Palette.danger)
          .fixedSize(horizontal: false, vertical: true)
      }

      Divider().frame(maxWidth: 320)
      HStack {
        RestoreBackupButton()
        Button("Create a New Vault…") { confirmingNew = true }
      }
      .buttonStyle(.link).font(.caption)
    }
    .padding(40)
    .frame(maxWidth: 460)
    .alert("Create a new vault?", isPresented: $confirmingNew) {
      Button("Continue") { location.startOver() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "A new, empty vault will be made at \(location.displayPath). Your old vault isn't "
          + "touched, wherever it is now.")
    }
  }
}
