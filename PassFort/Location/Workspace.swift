import Foundation
import Observation
import PassFortVault

/// Builds the model for a vault's path and anti-rollback mark.
typealias MakeModel = @MainActor (_ databasePath: String, _ highWaterURL: URL?) -> AppModel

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
  /// Something that happened to the vault's files, to be said once.
  var notice: String?
  /// Whether the rename prompt is up.
  var isRenaming = false

  private let store: any VaultLocationStore
  private let checker: any FolderChecking
  private let supportDirectory: URL
  private let defaultDatabasePath: String
  private let makeModel: MakeModel
  private var isSwitching = false

  init(
    store: any VaultLocationStore = UserDefaultsVaultLocationStore(),
    checker: any FolderChecking = SystemFolderChecker(),
    supportDirectory: URL = .applicationSupportDirectory,
    defaultDatabasePath: String = VaultDatabase.defaultPath,
    backup: ((String) -> BackupModel)? = nil,
    makeModel: @escaping MakeModel = { AppModel(databasePath: $0, highWaterURL: $1) }
  ) {
    self.makeModel = makeModel
    self.store = store
    self.checker = checker
    self.supportDirectory = supportDirectory
    self.defaultDatabasePath = defaultDatabasePath
    let location = VaultLocationModel.resolve(
      store: store, checker: checker, supportDirectory: supportDirectory,
      defaultDatabasePath: defaultDatabasePath)
    self.location = location
    self.model = makeModel(location.databasePath, location.highWaterURL)
    self.backup = backup?(location.databasePath) ?? BackupModel(databasePath: location.databasePath)
    connect()
  }

  /// A bare vault becomes a package while it is open: follow it, without locking.
  private func connect() {
    model.planPackage = { [weak self] name in
      guard let self, !backup.isPaused else { return nil }
      return location.packagePlan(name: name)
    }
    model.didMoveToPackage = { [weak self] notice in
      self?.relocate()
      self?.notice = notice
    }
  }

  private func relocate() {
    location = VaultLocationModel.resolve(
      store: store, checker: checker, supportDirectory: supportDirectory,
      defaultDatabasePath: defaultDatabasePath)
    backup.use(databasePath: location.databasePath)
  }

  /// Not while a vault is being created or unlocked, moved, or restored over.
  var canSwitch: Bool {
    !isSwitching && model.state.allowsFileMoves && !location.isBusy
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

  var canRename: Bool { canSwitch && location.canRename && model.state != .needsVault }
  var canMove: Bool { canSwitch && location.isUsable && model.state != .needsVault }

  /// Take the folder the user picked around a package that was opened on its own.
  func grant(folder: URL) -> Bool {
    openError = nil
    do {
      try location.grant(folder: folder)
      relocate()  // the same file, reached through its folder: nothing to lock
      return true
    } catch {
      openError = (error as? AppError)?.message ?? AppError.io(error.localizedDescription).message
      return false
    }
  }

  /// Make a new vault called `name` and switch to it. The current one is not touched.
  func createVault(
    named name: String, in folder: URL?, password: Data, recovery: Bool
  ) async -> AppError? {
    await addVault(named: name, in: folder) {
      await $0.createVault(password: password, recovery: recovery)
    }
  }

  /// The same, for a vault another device syncs.
  func joinVault(
    named name: String, in folder: URL?, endpoint: URL, vaultID: UUID, password: Data
  ) async -> AppError? {
    await addVault(named: name, in: folder) {
      await $0.joinVault(endpoint: endpoint, vaultID: vaultID, password: password)
    }
  }

  /// Build the vault beside whatever is open, and only once it exists leave that for it.
  private func addVault(
    named name: String, in folder: URL?, _ make: (AppModel) async -> AppError?
  ) async -> AppError? {
    guard canSwitch else { return .notNow("PassFort is busy with the vault. Try again.") }
    isSwitching = true
    defer { isSwitching = false }
    let scoped = folder?.startAccessingSecurityScopedResource() ?? false
    defer { if scoped { folder?.stopAccessingSecurityScopedResource() } }

    var made: URL?
    do {
      let new = try location.newVault(named: name, in: folder)
      let next = makeModel(new.databasePath, new.highWaterURL)
      made = new.package
      if let error = await make(next) {
        try? FileManager.default.removeItem(at: new.package)
        return error
      }
      VaultPackage.markAsPackage(new.package)
      let opening = try location.opening(new: new)
      await close()
      try location.commit(opening)
      relocate()
      model = next
      connect()
      generation += 1
      return nil
    } catch {
      if let made { try? FileManager.default.removeItem(at: made) }
      return error as? AppError ?? .io(error.localizedDescription)
    }
  }

  /// Move the vault into `folder` and carry on there.
  func move(to folder: URL) async {
    guard canMove else { return }
    isSwitching = true
    defer { isSwitching = false }
    let moved = await location.move(
      to: folder,
      VaultLocationModel.Hooks(
        begin: { [backup] in
          if backup.isReadingVault { return "A backup is running. Try again in a moment." }
          backup.setPaused(true)  // no lock-time backup may read the files mid-move
          return nil
        },
        releaseVault: { [model] in
          if model.state != .needsVault { await model.lockAndRelease() }
        },
        abandon: { [backup] in backup.setPaused(false) }))
    guard let moved else { return }
    rebuild()
    backup.setPaused(false)
    notice =
      "Moved to \(moved.destination)."
      + (moved.oldKeptAs.map { " The old copy is kept as “\($0)”." } ?? "")
  }

  /// Look for the vault again (a drive reconnected, a file put back).
  func retry() async {
    guard canSwitch else { return }
    await reload()
  }

  /// Rename the vault. It is locked first: its files can't move while open.
  func rename(to name: String) async {
    guard canRename, name != location.displayName else { return }
    openError = nil
    isSwitching = true
    defer { isSwitching = false }
    await close()
    do {
      try location.rename(to: name)
    } catch {
      openError = (error as? AppError)?.message ?? AppError.io(error.localizedDescription).message
    }
    rebuild()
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

  /// Lock and let go of the current vault, backing it up as any lock would -- unless its file is
  /// gone, and there is nothing to back up. Waits only until the backup has read the vault.
  private func close() async {
    guard model.state != .needsVault else { return }
    let wasUnlocked = model.state == .unlocked && model.vaultFileExists
    await model.lockAndRelease()
    if wasUnlocked { await backup.backUpBeforeLeaving() }
  }

  private func rebuild() {
    relocate()
    model = makeModel(location.databasePath, location.highWaterURL)
    connect()
    generation += 1
  }
}
