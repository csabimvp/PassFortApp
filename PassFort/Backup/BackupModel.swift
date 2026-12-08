import Foundation
import Observation
import PassFortVault

/// Everything one backup run does, off the main actor: check the vault, snapshot it locally,
/// hand the file to the destination, prune. Knows nothing about UI state.
nonisolated enum BackupJob {
  /// The last version successfully backed up, for the "skip if nothing changed" rule.
  struct Since: Sendable, Equatable {
    let vaultID: UUID
    let version: UInt64
  }

  struct Result: Sendable, Equatable {
    let date: Date
    let vaultID: UUID
    let version: UInt64
    let name: String
  }

  enum Outcome: Sendable, Equatable {
    case skippedUnchanged
    case backedUp(Result)
  }

  /// - Parameter skipIf: when the live vault is still exactly this version, do nothing.
  /// - Parameter vaultRead: called once the local copy is made: the vault's files are not touched
  ///   after it, only the destination.
  @concurrent static func run(
    databasePath: String, destination: any BackupDestination, keep: Int, skipIf since: Since?,
    vaultRead: @Sendable () async -> Void
  ) async throws -> Outcome {
    guard let current = VaultBackup.inspect(URL(fileURLWithPath: databasePath)) else {
      throw AppError.notAVault
    }
    if let since, since.vaultID == current.vaultID, since.version == current.vaultVersion {
      return .skippedUnchanged
    }

    let now = Date()
    let fileName = VaultBackup.fileName(
      vaultID: current.vaultID, at: now, name: VaultPackage.name(ofDatabase: databasePath))
    let scratch = FileManager.default.temporaryDirectory
      .appending(path: "passfort-upload-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: scratch) }

    let local = scratch.appending(path: fileName)
    let info: VaultBackup.Info
    do {
      info = try VaultBackup.create(databasePath: databasePath, to: local)
    } catch VaultBackup.Failure.notAVault {
      throw AppError.notAVault
    }
    await vaultRead()

    let stored = try await destination.store(local)
    // A prune failure must not turn a good backup into a failed one.
    _ = try? await destination.prune(vaultID: info.vaultID, keep: keep)

    return .backedUp(
      Result(date: now, vaultID: info.vaultID, version: info.vaultVersion, name: stored))
  }
}

/// The Settings ▸ Backup state: the chosen folder, the last run's outcome, and the rules for when
/// to run. UI-free and driven directly by tests; the real work is `BackupJob`.
///
/// Backup works on the sealed file, so it needs no unlock and no key: it runs just as well while
/// the vault is locked, which is exactly when the automatic one fires.
@MainActor @Observable
final class BackupModel {
  enum Status: Equatable {
    case idle
    case running
    case succeeded(Date, vaultVersion: UInt64)
    /// The message to show; persisted so a failed automatic backup is still visible after relaunch.
    case failed(String)
  }

  /// `UserDefaults` keys, shared with the Settings view's `@AppStorage`.
  enum Keys {
    static let onLock = "backup.onLock"
    static let keep = "backup.keep"
    static let lastDate = "backup.lastDate"
    static let lastVersion = "backup.lastVersion"
    static let lastVaultID = "backup.lastVaultID"
    static let lastFailure = "backup.lastFailure"
    /// Each vault's last backup, by vault id. The three `last…` keys above are from when there was
    /// one vault, and are only read.
    static let records = "backup.records"
  }

  /// A few, not one: a mistaken delete, backed up at the next lock, must not replace the only good
  /// copy.
  static let defaultKeep = 5

  private(set) var status: Status
  private(set) var folderName: String?
  /// How many backups of the last backed-up vault the folder holds, for the Backup tab. `nil` until
  /// counted, with no folder or no backup yet, or when the folder can't be read.
  private(set) var backupCount: Int?

  /// From the start of a run until it has its copy of the vault. Only that part needs the vault's
  /// files; the rest is between the copy and the folder, and takes as long as a missing share does.
  private(set) var isReadingVault = false
  private var waitingForRead: [CheckedContinuation<Void, Never>] = []

  private var databasePath: String
  private let destination: any BackupDestination
  private let bookmarks: any BookmarkStore
  private let defaults: UserDefaults

  init(
    databasePath: String = VaultDatabase.defaultPath,
    destination: any BackupDestination = FolderDestination(),
    bookmarks: any BookmarkStore = UserDefaultsBookmarkStore(),
    defaults: UserDefaults = .standard
  ) {
    self.databasePath = databasePath
    self.destination = destination
    self.bookmarks = bookmarks
    self.defaults = defaults
    self.status = Self.persistedStatus(in: defaults, vaultID: Self.vaultID(at: databasePath))
    self.folderName = destination.isConfigured ? destination.displayName : nil
  }

  var hasFolder: Bool { folderName != nil }
  var isRunning: Bool { status == .running }

  /// Where the NAS folder lives, as a hint for a restore file picker to open in.
  var folderURL: URL? { destination.isConfigured ? destination.folderURL : nil }

  /// The folder, once actually reached.
  func reachableFolder() async -> URL? { await destination.reachableFolder() }

  /// Set while a restore swaps the vault files: no backup may read them mid-swap. The restore keeps
  /// the replaced vault as a safety copy, so skipping the lock-time backup loses nothing.
  private(set) var isPaused = false
  func setPaused(_ paused: Bool) { isPaused = paused }

  /// Back up automatically when the vault locks (on by default; inert until a folder is chosen).
  var backsUpOnLock: Bool {
    defaults.object(forKey: Keys.onLock) == nil ? true : defaults.bool(forKey: Keys.onLock)
  }

  var keep: Int {
    let stored = defaults.integer(forKey: Keys.keep)
    return stored > 0 ? stored : Self.defaultKeep
  }

  /// A failure the user hasn't seen resolved -- drives the note on the Unlock screen.
  var failureMessage: String? {
    if case .failed(let message) = status { return message }
    return nil
  }

  /// Another vault is current. The folder is the same one; backups are told apart by vault id.
  func use(databasePath: String) {
    self.databasePath = databasePath
    backupCount = nil
    reloadStatus()
  }

  /// Show the current vault's last backup. A run in progress keeps showing as one.
  private func reloadStatus() {
    guard !isRunning else { return }
    status = Self.persistedStatus(in: defaults, vaultID: currentVaultID)
  }

  private var currentVaultID: UUID? { Self.vaultID(at: databasePath) }

  private static func vaultID(at databasePath: String) -> UUID? {
    VaultBackup.inspect(URL(fileURLWithPath: databasePath))?.vaultID
  }

  // MARK: - Folder

  /// Remember a folder the user just picked in an open panel (call while its grant is live).
  func setFolder(_ url: URL) throws {
    bookmarks.save(try FolderDestination.makeBookmark(for: url))
    folderName = destination.displayName
    defaults.removeObject(forKey: Keys.lastFailure)
    if case .failed = status { reloadStatus() }
  }

  func removeFolder() {
    bookmarks.save(nil)
    folderName = nil
    backupCount = nil
  }

  /// Count this vault's backups in the folder (`backupCount`). Called after each run and when the
  /// tab appears; a folder that can't be read leaves the count unknown.
  func refreshCount() async {
    reloadStatus()  // New Vault and Restore change which vault is at the path
    guard destination.isConfigured, let vaultID = currentVaultID, last(of: vaultID) != nil else {
      backupCount = nil
      return
    }
    backupCount = try? await destination.list(vaultID: vaultID).count
  }

  // MARK: - Running

  /// "Back Up Now". Always writes a new file, and reports every failure.
  func backUpNow() async { await start(manual: true)?.value }

  /// Is `old -> new` a real lock -- the vault was open and now is not? A failed unlock attempt
  /// (`.unlocking -> .locked(error)`) and a repeated `.locked` are not.
  static func isLock(from old: AppModel.State, to new: AppModel.State) -> Bool {
    guard old == .unlocked, case .locked = new else { return false }
    return true
  }

  /// The vault just locked. Backs up only if the setting is on, a folder is chosen, and the vault
  /// changed since the last backup. Failures are recorded, never thrown: locking must not wait.
  func vaultDidLock() async {
    guard backsUpOnLock else { return }
    await start(manual: false)?.value
  }

  /// The same, for a caller about to move or leave the vault's files: returns as soon as they have
  /// been read, and the copy to the folder carries on by itself.
  func backUpBeforeLeaving() async {
    if backsUpOnLock { _ = start(manual: false) }
    guard isReadingVault else { return }
    await withCheckedContinuation { waitingForRead.append($0) }
  }

  private func finishReading() {
    isReadingVault = false
    let waiting = waitingForRead
    waitingForRead = []
    for continuation in waiting { continuation.resume() }
  }

  /// Start a run, unless one is going or there is nothing to do it to.
  private func start(manual: Bool) -> Task<Void, Never>? {
    guard !isRunning, !isPaused else { return nil }
    guard destination.isConfigured else {
      if manual { fail(AppError.backupNotConfigured) }
      return nil
    }

    let previous = status
    status = .running
    isReadingVault = true
    let since: BackupJob.Since? =
      manual
      ? nil
      : currentVaultID.flatMap { id in
        last(of: id).map { BackupJob.Since(vaultID: id, version: $0.version) }
      }
    // Taken now: another vault may be current by the time the task runs.
    let (databasePath, destination, keep) = (databasePath, destination, keep)

    return Task {
      defer { finishReading() }  // nothing to copy, or it failed before copying
      do {
        let outcome = try await BackupJob.run(
          databasePath: databasePath, destination: destination, keep: keep, skipIf: since,
          vaultRead: { await self.finishReading() })
        switch outcome {
        case .skippedUnchanged:
          status = previous
        case .backedUp(let result):
          record(result)
          folderName = destination.displayName  // the folder may have moved
          status = .idle  // not "running", so the current vault's own record is shown
          await refreshCount()
        }
      } catch {
        fail(error)
      }
    }
  }

  // MARK: - Persistence

  private struct Last: Codable {
    let date: Date
    let version: UInt64
  }

  private func last(of vaultID: UUID) -> Last? { Self.last(of: vaultID, in: defaults) }

  private static func last(of vaultID: UUID, in defaults: UserDefaults) -> Last? {
    if let data = defaults.dictionary(forKey: Keys.records)?[vaultID.uuidString] as? Data,
      let record = try? JSONDecoder().decode(Last.self, from: data)
    {
      return record
    }
    guard defaults.string(forKey: Keys.lastVaultID) == vaultID.uuidString,
      let date = defaults.object(forKey: Keys.lastDate) as? Date,
      let version = defaults.object(forKey: Keys.lastVersion) as? Int
    else { return nil }
    return Last(date: date, version: UInt64(max(version, 0)))
  }

  private func record(_ result: BackupJob.Result) {
    var records = defaults.dictionary(forKey: Keys.records) ?? [:]
    records[result.vaultID.uuidString] = try? JSONEncoder().encode(
      Last(date: result.date, version: result.version))
    defaults.set(records, forKey: Keys.records)
    defaults.removeObject(forKey: Keys.lastFailure)
    status = .succeeded(result.date, vaultVersion: result.version)
  }

  private func fail(_ error: Error) {
    let message = (error as? AppError)?.message ?? AppError.io(error.localizedDescription).message
    defaults.set(message, forKey: Keys.lastFailure)
    status = .failed(message)
  }

  /// A failure is the folder's, so it shows whichever vault is open.
  private static func persistedStatus(in defaults: UserDefaults, vaultID: UUID?) -> Status {
    if let message = defaults.string(forKey: Keys.lastFailure) { return .failed(message) }
    if let vaultID, let last = last(of: vaultID, in: defaults) {
      return .succeeded(last.date, vaultVersion: last.version)
    }
    return .idle
  }
}
