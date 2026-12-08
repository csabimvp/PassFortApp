import Foundation
import PassFortVault
import SwiftUI

/// The Unlock screen's "Forgot password?": the recovery key and a new master password (§5.6). On
/// success `AppModel` goes on to show the key that replaces the one typed here.
struct RecoveryResetForm: View {
  @Environment(AppModel.self) private var model
  let onCancel: () -> Void

  @State private var key = ""
  @State private var new = ""
  @State private var confirm = ""
  /// The text typed isn't a recovery key at all (length or check symbol).
  @State private var unreadableKey = false
  @FocusState private var keyFocused: Bool

  private var canSubmit: Bool {
    !key.isEmpty && !new.isEmpty && new == confirm && !model.state.isUnlocking
  }

  var body: some View {
    VStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 8) {
        TextField("Recovery key", text: $key, axis: .vertical)
          .lineLimit(2...3)
          .font(.system(.body, design: .monospaced))
          .autocorrectionDisabled()
          .focused($keyFocused)
          .onChange(of: key) { unreadableKey = false }
        SecureField("New password", text: $new)
        SecureField("Repeat new password", text: $confirm)
        if !confirm.isEmpty, new != confirm {
          Text("Passwords don't match.").font(.caption).foregroundStyle(Palette.danger)
        }
      }
      .textFieldStyle(.roundedBorder)
      .disabled(model.state.isUnlocking)
      .onSubmit { submit() }

      if unreadableKey {
        Label("That doesn't look like a recovery key.", systemImage: "xmark.octagon")
          .foregroundStyle(Palette.danger)
      } else if case .locked(let error?) = model.state {
        UnlockErrorBanner(error: error, canAccept: canSubmit) { submit(acceptingRestore: true) }
      }

      Button {
        submit()
      } label: {
        SpinnerLabel(title: "Reset Password", isBusy: model.state.isUnlocking)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .keyboardShortcut(.defaultAction)
      .disabled(!canSubmit)

      Button("Cancel", action: onCancel)
        .buttonStyle(.link)
        .foregroundStyle(Palette.primary)
        .font(.caption)
        .keyboardShortcut(.cancelAction)
        .disabled(model.state.isUnlocking)
    }
    .frame(maxWidth: 320)
    .onAppear { keyFocused = true }
  }

  private func submit(acceptingRestore: Bool = false) {
    guard canSubmit else { return }
    guard let parsed = try? RecoveryKey(grouped: key) else {
      unreadableKey = true
      return
    }
    let password = Data(new.utf8)
    Task {
      await model.recover(key: parsed, newPassword: password, acceptingRestore: acceptingRestore)
    }
  }
}

#Preview {
  RecoveryResetForm {}
    .environment(AppModel(databasePath: "/tmp/passfort-preview-nonexistent.sqlite"))
    .padding(40)
}
