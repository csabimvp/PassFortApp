import SwiftUI

/// Join a vault another device syncs (`m5-sync.md` A.11): the server, the vault id -- or one
/// pasted invite holding both -- and that vault's master password, plus a name for this Mac's copy.
/// From the first screen and from File ▸ Join Synced Vault….
struct JoinVaultView: View {
  @Environment(Workspace.self) private var workspace
  @Environment(\.dismiss) private var dismiss

  @State private var name = ""
  @State private var folder: URL?
  @State private var endpointText = SyncEndpoint.lastUsed?.absoluteString ?? ""
  @State private var vaultText = ""
  @State private var password = ""
  @State private var working = false
  @State private var error: AppError?

  private var endpoint: URL? { SyncEndpoint.parse(endpointText) }
  private var vaultID: UUID? {
    UUID(uuidString: vaultText.trimmingCharacters(in: .whitespacesAndNewlines))
  }
  private var canSubmit: Bool {
    !name.isEmpty && endpoint != nil && vaultID != nil && !password.isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Join Synced Vault").font(.title3).bold()

      TextField("Server or invite link", text: $endpointText)
        .onChange(of: endpointText) { _, text in
          guard let invite = SyncInvite.parse(text) else { return }
          endpointText = invite.endpoint.absoluteString
          vaultText = invite.vaultID.uuidString.lowercased()
        }
      TextField("Vault ID", text: $vaultText)
        .font(.system(.body, design: .monospaced))
      SecureField("Master password", text: $password)
      Divider()
      NewVaultFields(name: $name, folder: $folder)

      if let error {
        Label(error.message, systemImage: "xmark.octagon")
          .font(.callout).foregroundStyle(Palette.danger)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        if working { ProgressView().controlSize(.small) }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Join", action: submit)
          .keyboardShortcut(.defaultAction)
          .disabled(working || !canSubmit)
      }
    }
    .disabled(working)
    .textFieldStyle(.roundedBorder)
    .padding(24)
    .frame(width: 420)
  }

  private func submit() {
    guard let endpoint, let vaultID else { return }
    working = true
    error = nil
    let bytes = Data(password.utf8)
    let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
    Task {
      error = await workspace.joinVault(
        named: chosen, in: folder, endpoint: endpoint, vaultID: vaultID, password: bytes)
      working = false
      if error == nil {
        SyncEndpoint.lastUsed = endpoint
        dismiss()
      }
    }
  }
}
