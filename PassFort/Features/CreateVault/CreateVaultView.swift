import Foundation
import SwiftUI

/// The `.needsVault` screen: pick a master password (twice) and, by default,
/// generate a recovery key. Calibration + creation run in `AppModel.createVault`.
struct CreateVaultView: View {
  @Environment(AppModel.self) private var model
  /// Optional so previews that only inject `AppModel` keep working.
  @Environment(VaultLocationModel.self) private var location: VaultLocationModel?
  @State private var password = ""
  @State private var confirm = ""
  @State private var withRecovery = true
  @State private var working = false
  @State private var error: AppError?
  @State private var joining = false

  private var passwordsMatch: Bool { !password.isEmpty && password == confirm }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Create a vault").font(.title2).bold()

      SecureField("Master password", text: $password)
        .textFieldStyle(.roundedBorder)
      SecureField("Repeat password", text: $confirm)
        .textFieldStyle(.roundedBorder)
      if !confirm.isEmpty, password != confirm {
        Text("Passwords don't match.").font(.caption).foregroundStyle(Palette.danger)
      }

      Toggle("Also create a recovery key", isOn: $withRecovery)
      Text("A recovery key is another way in if you forget this password. You'll see it once.")
        .font(.caption).foregroundStyle(.secondary)

      if let error {
        Label(error.message, systemImage: "xmark.octagon")
          .font(.callout).foregroundStyle(Palette.danger)
      }

      HStack {
        Spacer()
        Button("Create vault", action: create)
          .keyboardShortcut(.defaultAction)
          .disabled(working || !passwordsMatch)
      }

      if working { ProgressView("Calibrating & creating…") }

      Divider()
      Text("Already have a vault?").font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 12) {
        Button("Open Vault…") { location?.chooseAndLocate() }
        RestoreBackupButton()
        Button("Join a Synced Vault…") { joining = true }
          .disabled(!model.syncAvailable)
      }
      .buttonStyle(.link).font(.caption)

      if case .failed(let message) = location?.step {
        Label(message, systemImage: "xmark.octagon")
          .font(.callout).foregroundStyle(Palette.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(32)
    .frame(width: 400)
    .disabled(working)
    .sheet(isPresented: $joining) {
      JoinVaultView(mode: .firstRun).environment(model)
    }
  }

  private func create() {
    working = true
    error = nil
    let bytes = Data(password.utf8)
    Task {
      error = await model.createVault(password: bytes, recovery: withRecovery)
      working = false
      if error == nil {
        password = ""
        confirm = ""
      }
    }
  }
}

#Preview {
  CreateVaultView()
    .environment(AppModel(databasePath: "/tmp/passfort-preview-nonexistent.sqlite"))
}
