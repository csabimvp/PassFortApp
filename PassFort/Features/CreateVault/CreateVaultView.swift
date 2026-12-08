import Foundation
import PassFortVault
import SwiftUI

/// The `.needsVault` screen: pick a master password (twice) and, by default,
/// generate a recovery key. Calibration + creation run in `AppModel.createVault`.
struct CreateVaultView: View {
  @Environment(AppModel.self) private var model
  /// Optional so previews that only inject `AppModel` keep working.
  @Environment(Workspace.self) private var workspace: Workspace?
  @State private var name = "My Vault"
  @State private var password = ""
  @State private var confirm = ""
  @State private var withRecovery = true
  @State private var working = false
  @State private var error: AppError?
  @State private var joining = false

  private var passwordsMatch: Bool { !password.isEmpty && password == confirm }
  /// A vault going back where a package was keeps that package's name.
  private var asksForName: Bool {
    guard let path = workspace?.location.databasePath else { return false }
    return VaultPackage.package(ofDatabase: path) == nil
  }
  private var nameIsUsable: Bool { !asksForName || VaultPackage.isValidName(name) }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Create a vault").font(.title2).bold()

      if asksForName {
        TextField("Vault name", text: $name)
          .textFieldStyle(.roundedBorder)
        if !nameIsUsable {
          Text("That can't be used as a file name.").font(.caption).foregroundStyle(Palette.danger)
        }
      }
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
          .disabled(working || !passwordsMatch || !nameIsUsable)
      }

      if working { ProgressView("Calibrating & creating…") }

      Divider()
      Text("Already have a vault?").font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 12) {
        Button("Open Vault…") { workspace?.chooseAndOpen() }
        RestoreBackupButton()
        Button("Join Synced Vault…") { joining = true }
          .disabled(!model.syncAvailable || workspace == nil)
      }
      .buttonStyle(.link).font(.caption)
    }
    .padding(32)
    .frame(width: 400)
    .disabled(working)
    .sheet(isPresented: $joining) {
      if let workspace {
        JoinVaultView().environment(model).environment(workspace)
      }
    }
  }

  private func create() {
    working = true
    error = nil
    let bytes = Data(password.utf8)
    Task {
      error = await model.createVault(
        password: bytes, recovery: withRecovery, name: asksForName ? name : nil)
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
