import SwiftUI

/// Shown instead of the whole app when a chosen vault folder can't be reached (an unplugged drive,
/// a deleted folder). It must never fall through to "Create a vault": that would quietly start a
/// second, empty vault.
struct VaultLocationUnavailableView: View {
  @Environment(VaultLocationModel.self) private var location
  @Environment(Workspace.self) private var workspace

  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "externaldrive.badge.exclamationmark")
        .font(.largeTitle).foregroundStyle(.secondary)
      Text("Vault not available").font(.title2).bold()
      Text(location.unavailableReason ?? "PassFort can't reach the vault's folder.")
        .multilineTextAlignment(.center)
      Text(location.displayPath)
        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
        .textSelection(.enabled)

      HStack {
        Button("Try Again") { Task { await workspace.retry() } }
          .keyboardShortcut(.defaultAction)
        Button("Open Vault…") { workspace.chooseAndOpen() }
      }
    }
    .padding(40)
    .frame(maxWidth: 460)
  }
}
