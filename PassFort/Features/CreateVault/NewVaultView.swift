import SwiftUI

/// File ▸ New Vault: a name, a folder and a password. The current vault stays where it is.
struct NewVaultView: View {
  @Environment(Workspace.self) private var workspace
  @Environment(\.dismiss) private var dismiss

  @State private var name = ""
  @State private var folder: URL?
  @State private var password = ""
  @State private var confirm = ""
  @State private var withRecovery = true
  @State private var working = false
  @State private var error: AppError?

  private var canSubmit: Bool { !name.isEmpty && !password.isEmpty && password == confirm }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("New Vault").font(.title3).bold()

      NewVaultFields(name: $name, folder: $folder)
      SecureField("Password", text: $password)
      SecureField("Repeat password", text: $confirm)
      if !confirm.isEmpty, password != confirm {
        Text("Passwords don't match.").font(.caption).foregroundStyle(Palette.danger)
      }
      Toggle("Recovery key", isOn: $withRecovery)

      if let error {
        Label(error.message, systemImage: "xmark.octagon")
          .font(.callout).foregroundStyle(Palette.danger)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        if working { ProgressView().controlSize(.small) }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Create", action: submit)
          .keyboardShortcut(.defaultAction)
          .disabled(working || !canSubmit)
      }
    }
    .disabled(working)
    .textFieldStyle(.roundedBorder)
    .padding(24)
    .frame(width: 400)
  }

  /// On success the window switches to the new vault, which closes this sheet.
  private func submit() {
    working = true
    error = nil
    let bytes = Data(password.utf8)
    let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
    Task {
      error = await workspace.createVault(
        named: chosen, in: folder, password: bytes, recovery: withRecovery)
      working = false
      if error == nil { dismiss() }
    }
  }
}
