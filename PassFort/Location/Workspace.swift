import Foundation
import Observation
import PassFortVault

/// The current vault's models, and swapping them for another vault's while the app runs. Opening a
/// vault never copies or moves it: the one being left stays where it is, locked.
@MainActor @Observable
final class Workspace {
  private(set) var location: VaultLocationModel
  private(set) var model: AppModel
  let backup: BackupModel
  /// Steps at every switch. Views key their own state to it, so nothing typed for one vault (a
  /// password, a picked file) carries into the next.
  private(set) var generation = 0
  /// Why the last Open didn't happen, for an alert.
  var openError: String?

  private let store: any VaultLocationStore
  private let checker: any FolderChecking
  private let supportDirectory: URL
  private let defaultDatabasePath: String
  private var isSwitching = false

  init(
    store: any VaultLocationStore = UserDefaultsVaultLocationStore(),
    checker: any FolderChecking = SystemFolderChecker(),
    supportDirectory: URL = .applicationSupportDirectory,
    defaultDatabasePath: String = VaultDatabase.defaultPath,
    backup: ((String) -> BackupModel)? = nil
  ) {
    self.store = store
    self.checker = checker
    self.supportDirectory = supportDirectory
    self.defaultDatabasePath = defaultDatabasePath
    let location = VaultLocationModel.resolve(
      store: store, checker: checker, supportDirectory: supportDirectory,
      defaultDatabasePath: defaultDatabasePath)
    self.location = location
    self.model = AppModel(
      databasePath: location.databasePath, highWaterURL: location.highWaterURL)
    self.backup = backup?(location.databasePath) ?? BackupModel(databasePath: location.databasePath)
  }

  /// Not while a vault is being created or unlocked, moved, or restored over.
  var canSwitch: Bool {
    !isSwitching && model.state.allowsFileMoves && !location.isBusy && !location.needsRelaunch
      && !backup.isPaused
  }

  var otherRecents: [RecentVault] {
    location.recents.filter { $0.databasePath != location.databasePath }
  }

  func open(folder: URL) async {
    await switchVault { try location.opening(folder: folder) }
  }

  func open(_ recent: RecentVault) async {
    await switchVault { try location.opening(recent: recent) }
  }

  /// The app came to the front: pick up what another program did to the vault meanwhile.
  func refresh() async {
    guard canSwitch, location.isUsable, model.state != .needsVault else { return }
    if model.vaultFileExists {
      await model.refreshIfChangedElsewhere()
    } else {
      await reload()  // moved or deleted: find it again, or say it is gone
    }
  }

  private func switchVault(_ check: () throws -> VaultLocationModel.Opening?) async {
    guard canSwitch else { return }
    openError = nil
    do {
      guard let opening = try check() else { return }  // already open
      isSwitching = true
      defer { isSwitching = false }
      await close()
      try location.commit(opening)
      rebuild()
    } catch {
      openError = (error as? AppError)?.message ?? AppError.io(error.localizedDescription).message
    }
  }

  private func reload() async {
    isSwitching = true
    defer { isSwitching = false }
    await close()
    rebuild()
  }

  /// Lock and let go of the current vault, backing it up first as any lock would -- unless its
  /// file is gone, and there is nothing to back up.
  private func close() async {
    guard model.state != .needsVault else { return }
    let wasUnlocked = model.state == .unlocked && model.vaultFileExists
    await model.lockAndRelease()
    if wasUnlocked { await backup.vaultDidLock() }
  }

  private func rebuild() {
    location = VaultLocationModel.resolve(
      store: store, checker: checker, supportDirectory: supportDirectory,
      defaultDatabasePath: defaultDatabasePath)
    backup.use(databasePath: location.databasePath)
    model = AppModel(databasePath: location.databasePath, highWaterURL: location.highWaterURL)
    generation += 1
  }
}
