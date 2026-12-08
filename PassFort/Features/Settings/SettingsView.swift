import SwiftUI

/// Settings ▸ General: preferences only, all `UserDefaults`, none of them secret. They apply
/// whether the vault is open or not.
struct SettingsView: View {
  @Environment(AppModel.self) private var model
  /// Optional so previews that only inject `AppModel` keep working.
  @Environment(QuickAccessController.self) private var quickAccess: QuickAccessController?
  @AppStorage(QuickAccessController.enabledKey) private var quickAccessEnabled = true
  @AppStorage(QuickAccessController.menuBarKey) private var showsMenuBarExtra = true
  @AppStorage("autoLockSeconds") private var autoLockSeconds = 300
  @AppStorage(Pasteboard.clearAfterKey) private var clearAfterSeconds = Pasteboard.defaultClearAfter

  var body: some View {
    Form {
      Section {
        Picker("Auto-lock", selection: $autoLockSeconds) {
          Text("1 minute").tag(60)
          Text("5 minutes").tag(300)
          Text("15 minutes").tag(900)
          Text("1 hour").tag(3600)
        }
        .onChange(of: autoLockSeconds) { model.autoLockSettingDidChange() }
        Picker("Clear clipboard", selection: $clearAfterSeconds) {
          Text("10 seconds").tag(10)
          Text("20 seconds").tag(20)
          Text("30 seconds").tag(30)
          Text("1 minute").tag(60)
          Text("2 minutes").tag(120)
        }
      }

      Section {
        Toggle(
          "Quick Access \(QuickAccessController.shortcutDescription)", isOn: $quickAccessEnabled
        )
        .onChange(of: quickAccessEnabled) { quickAccess?.applySetting() }
        if quickAccessEnabled, quickAccess?.hotKeyAvailable == false {
          Text("Another app is using \(QuickAccessController.shortcutDescription).")
            .font(.caption).foregroundStyle(Palette.warning)
        }
        Toggle("Show in menu bar", isOn: $showsMenuBarExtra)
      }
    }
    .settingsTab()
  }
}

extension View {
  /// Every Settings tab: a grouped form at one width, so switching tabs doesn't resize the window.
  func settingsTab() -> some View {
    formStyle(.grouped).frame(width: 500)
  }
}
