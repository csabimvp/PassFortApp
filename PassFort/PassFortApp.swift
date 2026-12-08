import AppKit
import SwiftUI

@main
struct PassFortApp: App {
  /// The vault window's scene id; its windows' identifiers start with it, which is how Settings
  /// finds one to bring forward (`LockedSettingsNotice`).
  static let mainWindowID = "main"

  @State private var workspace = Workspace()
  @State private var quickAccess = QuickAccessController()
  @State private var toasts = ToastCenter()
  @AppStorage(QuickAccessController.menuBarKey) private var showsMenuBarExtra = true
  @Environment(\.scenePhase) private var scenePhase

  private var model: AppModel { workspace.model }
  private var location: VaultLocationModel { workspace.location }
  private var backup: BackupModel { workspace.backup }

  /// The lock state of one vault: a change across a switch is not a lock.
  private struct LockState: Equatable {
    let generation: Int
    let state: AppModel.State
  }

  var body: some Scene {
    WindowGroup(id: Self.mainWindowID) {
      Group {
        if location.needsRelaunch {
          RelaunchRequiredView()
        } else if !location.isUsable {
          VaultLocationUnavailableView()
        } else {
          RootView()
        }
      }
        // Inside the environment below: the flow reads the models from it.
        .modifier(RestoreBackupFlow())
        .environment(model)
        .environment(toasts)
        .environment(backup)
        .environment(location)
        .environment(workspace)
        .tint(Palette.primary)
        .sheet(isPresented: bound(\.showingGenerator)) {
          PasswordGeneratorView().tint(Palette.primary)
        }
        .sheet(item: bound(\.vaultSheet)) { sheet in
          Group {
            switch sheet {
            case .newVault: NewVaultView()
            case .openVault: LoadVaultView()
            case .joinVault: JoinVaultView(mode: .replacingVault)
            }
          }
          .environment(model).environment(backup).environment(location)
          .tint(Palette.primary)
        }
        .modifier(AdoptOpenWindow(controller: quickAccess))
        .id(workspace.generation)
        .alert(
          "Couldn't open that vault",
          isPresented: Binding(
            get: { workspace.openError != nil }, set: { if !$0 { workspace.openError = nil } })
        ) {
          Button("OK") {}
        } message: {
          Text(workspace.openError ?? "")
        }
        .onChange(of: LockState(generation: workspace.generation, state: model.state)) { old, new in
          if old.generation == new.generation, BackupModel.isLock(from: old.state, to: new.state) {
            Task { await backup.vaultDidLock() }
          }
          // Not mid-swap, while the files are being moved about.
          if new.state != .unlocking { location.refreshVaultPresence() }
        }
        .onChange(of: scenePhase) { _, phase in
          if phase == .background { model.lock() }
        }
        .onReceive(
          NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
          Task { await workspace.refresh() }
        }
    }
    .defaultSize(width: 1240, height: 720)
    .commands {
      VaultFileCommands(workspace: workspace)
      AccountCommands()
      CommandMenu("Tools") {
        Button("Generate Password…") { model.showingGenerator = true }
          .keyboardShortcut("g", modifiers: [.command, .option])
        Button("Quick Access (\(QuickAccessController.shortcutDescription))") { quickAccess.show() }
        Divider()
        Button("Import from Password Safe…") { model.showingImport = true }
          .disabled(model.state != .unlocked)
        Button("Import from Another Vault…") { model.showingVaultImport = true }
          .disabled(model.state != .unlocked)
      }
    }

    Window("Quick Access", id: QuickAccessController.windowID) {
      QuickAccessView()
        .environment(model)
        .environment(quickAccess)
        .tint(Palette.primary)
        .id(workspace.generation)
    }
    .windowResizability(.contentSize)
    .windowStyle(.hiddenTitleBar)
    .defaultPosition(.center)

    MenuBarExtra("PassFort", systemImage: "key.fill", isInserted: $showsMenuBarExtra) {
      QuickAccessView()
        .environment(model)
        .environment(quickAccess)
        .tint(Palette.primary)
        .modifier(AdoptOpenWindow(controller: quickAccess))
        .id(workspace.generation)
    }
    .menuBarExtraStyle(.window)

    Settings {
      TabView {
        SettingsView().environment(model).environment(quickAccess).tint(Palette.primary)
          .tabItem { Label("General", systemImage: "gearshape") }
        SecuritySettingsView().environment(model)
          .tint(Palette.primary)
          .tabItem { Label("Security", systemImage: "lock.shield") }
        VaultLocationSettingsView().environment(model).environment(location).environment(backup)
          .tint(Palette.primary)
          .tabItem { Label("Vault", systemImage: "lock.doc") }
        BackupSettingsView().environment(model).environment(backup).environment(location)
          .tint(Palette.primary)
          .tabItem { Label("Backup", systemImage: "externaldrive") }
        SyncSettingsView().environment(model)
          .tint(Palette.primary)
          .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
      }
      .id(workspace.generation)
      .toastHost()
    }
  }

  /// A binding into whichever `AppModel` is current.
  private func bound<Value>(_ path: ReferenceWritableKeyPath<AppModel, Value>) -> Binding<Value> {
    Binding(get: { workspace.model[keyPath: path] }, set: { workspace.model[keyPath: path] = $0 })
  }
}

/// Hands the environment's `openWindow` to the Quick Access controller, so the global shortcut can
/// open its window from outside any view.
private struct AdoptOpenWindow: ViewModifier {
  @Environment(\.openWindow) private var openWindow
  let controller: QuickAccessController

  func body(content: Content) -> some View {
    content.onAppear { controller.adopt(openWindow) }
  }
}
