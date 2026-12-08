import AppKit
import Foundation
import PassFortVault
import SwiftUI

/// The `.locked` / `.unlocking` screen: which vault, a `SecureField` (with a Caps Lock warning), an
/// Unlock button, and a banner for the last failure. The rollback banner carries the one action the
/// user can take themselves — the GUI's `verify --accept-restore`. Restore from Backup shows only
/// when the vault itself is the problem; File ▸ Restore from Backup… is always there.
struct UnlockView: View {
  @Environment(AppModel.self) private var model
  /// Optional so previews that only inject `AppModel` keep working.
  @Environment(BackupModel.self) private var backup: BackupModel?
  @Environment(VaultLocationModel.self) private var location: VaultLocationModel?
  @Environment(Workspace.self) private var workspace: Workspace?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var password = ""
  /// Steps at every wrong password, to shake the field.
  @State private var wrongAttempts = 0
  @FocusState private var passwordFocused: Bool
  @State private var capsLockOn = false

  var body: some View {
    VStack(spacing: 16) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 80, height: 80)
        .accessibilityHidden(true)
      // Which vault the password is for, and the way to another one.
      if let location {
        VaultSwitcher(location: location, workspace: workspace)
          .frame(maxWidth: 320)
      }

      VStack(alignment: .leading, spacing: 6) {
        SecureField("Master password", text: $password)
          .textFieldStyle(.roundedBorder)
          .focused($passwordFocused)
          .keyframeAnimator(initialValue: 0, trigger: wrongAttempts) { field, offset in
            field.offset(x: reduceMotion ? 0 : offset)
          } keyframes: { _ in
            LinearKeyframe(-10, duration: 0.06)
            LinearKeyframe(10, duration: 0.08)
            LinearKeyframe(-6, duration: 0.08)
            LinearKeyframe(6, duration: 0.08)
            LinearKeyframe(0, duration: 0.06)
          }
        if capsLockOn {
          Label("Caps Lock is on", systemImage: "capslock.fill")
            .font(.caption)
            .foregroundStyle(Palette.warning)
        }
      }
      .frame(maxWidth: 280)

      // A.8: another device changed the password; this Mac adopts it at an unlock that uses it.
      if model.headerChangedElsewhere {
        Label(SyncError.headerChangedElsewhere.message, systemImage: "info.circle")
          .font(.callout)
          .foregroundStyle(Palette.warning)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 320)
      }

      if case .locked(let error?) = model.state {
        errorBanner(error)
          .frame(maxWidth: 320)
          .transition(.opacity)
      }

      Button(action: unlock) {
        // The spinner takes the label's place, so nothing below moves while the key is derived.
        ZStack {
          Text("Unlock").opacity(model.state.isUnlocking ? 0 : 1)
          if model.state.isUnlocking {
            ProgressView().controlSize(.small).accessibilityLabel("Unlocking")
          }
        }
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .frame(maxWidth: 280)
      .keyboardShortcut(.defaultAction)
      .disabled(password.isEmpty || model.state.isUnlocking)

      if case .locked(let error?) = model.state, error.suggestsRestore {
        RestoreBackupButton()
          .buttonStyle(.link)
          .foregroundStyle(Palette.primary)
          .font(.caption)
      }

      // A failed automatic backup happens while locked, with nobody watching -- say so here.
      if let failure = backup?.failureMessage {
        Label("Last backup failed. \(failure)", systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(Palette.warning)
          .frame(maxWidth: 320)
      }
    }
    .padding(40)
    .onModifierKeysChanged { _, keys in capsLockOn = keys.contains(.capsLock) }
    .animation(.default, value: model.state)
    .onAppear { passwordFocused = true }
    .onChange(of: model.state) { _, state in
      if state == .unlocked { password = "" }  // keep it on failure so a retry works
      if state == .locked(.wrongPassword) { wrongAttempts += 1 }
    }
  }

  private func unlock() {
    Task { await model.unlock(password: Data(password.utf8)) }
  }

  @ViewBuilder
  private func errorBanner(_ error: AppError) -> some View {
    switch error {
    case .rolledBack:
      VStack(spacing: 8) {
        Label(error.message, systemImage: "clock.arrow.circlepath")
        Text(
          "A restored backup and a rolled-back file look the same. "
            + "If you restored a backup on purpose, accept it:"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        Button("This was a backup I restored") {
          Task { await model.acceptRestoreAndRetry(password: Data(password.utf8)) }
        }
        .disabled(password.isEmpty || model.state.isUnlocking)
      }

    default:
      Label(error.message, systemImage: "xmark.octagon")
        .foregroundStyle(Palette.danger)
    }
  }
}

/// The vault's name as a menu of the others: the File menu's vault items, where the password is
/// typed. The path is the tooltip.
private struct VaultSwitcher: View {
  let location: VaultLocationModel
  /// `nil` in previews, which leaves the name alone.
  let workspace: Workspace?
  @Environment(AppModel.self) private var model

  var body: some View {
    if let workspace {
      Menu {
        ForEach(workspace.otherRecents, id: \.databasePath) { recent in
          Button(workspace.menuTitle(of: recent)) {
            Task { await workspace.open(recent) }
          }
        }
        if !workspace.otherRecents.isEmpty { Divider() }
        Button("Open Vault…") { workspace.chooseAndOpen() }
        Button("New Vault…") { model.vaultSheet = .newVault }
        Divider()
        Button("Show Vault in Finder") { workspace.showVaultInFinder() }
      } label: {
        HStack(spacing: 6) {
          name
          Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .disabled(!workspace.canSwitch)
      .help(location.displayPath)
    } else {
      name.help(location.displayPath)
    }
  }

  private var name: some View {
    HStack(spacing: 6) {
      Image(systemName: "lock.square.stack").foregroundStyle(Palette.primary)
      Text(location.displayName).lineLimit(1).truncationMode(.middle)
    }
    .font(.title2.weight(.semibold))
  }
}

#Preview {
  UnlockView()
    .environment(AppModel(databasePath: "/tmp/passfort-preview-nonexistent.sqlite"))
}
