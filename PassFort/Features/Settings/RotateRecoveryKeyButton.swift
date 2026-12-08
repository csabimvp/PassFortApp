import PassFortVault
import SwiftUI

/// "New Key…" for the recovery key: asks first, because the current key stops working at once, then
/// shows the new key in a sheet on the window the button is in. A failure says so instead of doing
/// nothing.
struct RotateRecoveryKeyButton: View {
  @Environment(AppModel.self) private var model

  @State private var confirming = false
  @State private var working = false
  @State private var presented: PresentedKey?
  @State private var error: AppError?

  var body: some View {
    Button("New Key…") { confirming = true }
      .disabled(model.state != .unlocked || working)
      .alert("New recovery key?", isPresented: $confirming) {
        Button("Cancel", role: .cancel) {}
        Button("New Key") { Task { await rotate() } }
      } message: {
        Text("The current key stops working. The new one is shown once.")
      }
      .sheet(item: $presented) { presented in
        RecoveryKeyPanel(key: presented.key, replacesPrevious: true) { self.presented = nil }
          .padding(24)
          .frame(width: 420)
          .interactiveDismissDisabled()
      }
      .alert(
        "Couldn't make a new recovery key",
        isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
      ) {
        Button("OK") { error = nil }
      } message: {
        Text(error?.message ?? "")
      }
      // A key must not stay on screen once the vault locks.
      .onChange(of: model.state) { if model.state != .unlocked { presented = nil } }
  }

  private func rotate() async {
    working = true
    defer { working = false }
    switch await model.rotateRecoveryKey() {
    case .success(let key): presented = PresentedKey(key: key)
    case .failure(let failure): error = failure
    }
  }

  /// A key as a sheet item; a fresh id each time, so rotating twice shows the sheet twice.
  private struct PresentedKey: Identifiable {
    let id = UUID()
    let key: RecoveryKey
  }
}
