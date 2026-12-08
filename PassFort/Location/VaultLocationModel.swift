import Foundation
import Observation
import PassFortVault

/// Where the live vault is, and moving it. The location is decided once at launch and does not
/// change while the app runs: a move finishes by asking for a relaunch. UI-free; tests drive it.
@MainActor @Observable
final class VaultLocationModel {
  struct Moved: Equatable {
    /// Where the vault will be at the next launch, for the message.
    let destination: String
    /// The old files, kept aside rather than deleted.
    let oldKeptAs: String?
    /// A different older file that was at the destination and was kept aside.
    let replacedKeptAs: String?
  }

  enum Step: Equatable {
    case idle
    case working
    case movedNeedsRelaunch(Moved)
    case failed(String)
  }

  /// What a move needs from the rest of the app (the same shape as `RestoreModel.Hooks`). There is
  /// no `reload`: a successful move ends in a relaunch, not a live swap.
  struct Hooks {
    /// Called first. Returns a reason to refuse (a backup is mid-run), or `nil` to go ahead.
    var begin: () -> String?
    /// Close the open vault so its files can move; returns once nothing holds it open.
    var releaseVault: () async -> Void
    /// Called when a move did *not* happen, so whatever `begin` paused can resume.
    var abandon: () -> Void
  }

  let resolution: VaultLocation.Resolution
  private(set) var step: Step = .idle
  /// There was a vault at `databasePath` and there is none now. Only meaningful while the app has
  /// no vault; the screen then offers to find it rather than to create one.
  private(set) var isVaultMissing = false
  /// The vaults Open Recent offers, newest first, the current one included.
  private(set) var recents: [RecentVault] = []
  /// The stored record this location was resolved from; the store may since point elsewhere.
  private let record: VaultLocationRecord?

  private let store: any VaultLocationStore
  private let checker: any FolderChecking
  private let supportDirectory: URL
  private let defaultDatabasePath: String

  init(
    resolution: VaultLocation.Resolution,
    store: any VaultLocationStore = UserDefaultsVaultLocationStore(),
    checker: any FolderChecking = SystemFolderChecker(),
    supportDirectory: URL = .applicationSupportDirectory,
    defaultDatabasePath: String = VaultDatabase.defaultPath
  ) {
    self.resolution = resolution
    self.store = store
    self.checker = checker
    self.supportDirectory = supportDirectory
    self.defaultDatabasePath = defaultDatabasePath
    self.record = store.load()
    self.recents = store.loadRecents()
    refreshVaultPresence()
  }

  /// Resolve the real location (opening a chosen folder's security scope).
  static func resolve(
    store: any VaultLocationStore, checker: any FolderChecking, supportDirectory: URL,
    defaultDatabasePath: String
  ) -> VaultLocationModel {
    VaultLocationModel(
      resolution: VaultLocation.resolveAtLaunch(store: store), store: store, checker: checker,
      supportDirectory: supportDirectory, defaultDatabasePath: defaultDatabasePath)
  }

  // MARK: - What the rest of the app builds on

  var databasePath: String {
    switch resolution {
    case .standard: return defaultDatabasePath
    case .custom(let custom): return custom.databasePath
    case .unavailable(let path, _): return path
    }
  }

  /// `nil` for the default location (the sidecar beside the vault).
  var highWaterURL: URL? {
    switch resolution {
    case .standard: return nil
    case .custom(let custom): return markURL(named: custom.mark)
    case .unavailable: return markURL(named: record?.mark)
    }
  }

  private func markURL(named name: String?) -> URL {
    VaultLocation.markURL(named: name, supportDirectory: supportDirectory)
  }

  private func mark(of vault: RecentVault) -> HighWaterMark {
    vault.record.map { HighWaterMark(url: markURL(named: $0.mark)) }
      ?? HighWaterMark(sidecarFor: vault.databasePath)
  }

  var displayName: String { name(ofVaultAt: databasePath) }

  func name(ofVaultAt path: String) -> String {
    VaultLocation.displayName(databasePath: path, defaultDatabasePath: defaultDatabasePath)
  }

  var isUsable: Bool {
    if case .unavailable = resolution { return false }
    return true
  }

  var isCustom: Bool {
    if case .standard = resolution { return false }
    return true
  }

  var unavailableReason: String? {
    if case .unavailable(_, let reason) = resolution { return reason }
    return nil
  }

  var isBusy: Bool { step == .working }

  var needsRelaunch: Bool {
    if case .movedNeedsRelaunch = step { return true }
    return false
  }

  /// The vault's path with the home directory abbreviated, for display.
  var displayPath: String { (databasePath as NSString).abbreviatingWithTildeInPath }

  // MARK: - Is it still there?

  /// Remember the vault at `databasePath`, or notice that the one remembered there is gone. Called
  /// at launch and whenever the lock state settles.
  func refreshVaultPresence() {
    guard isUsable, !isBusy, !needsRelaunch else { return }  // not mid-move
    if let info = VaultBackup.inspect(URL(fileURLWithPath: databasePath)) {
      store.save(knownVault: KnownVault(path: databasePath, vaultID: info.vaultID))
      if !isCustom || record != nil {
        remember(RecentVault(vaultID: info.vaultID, databasePath: databasePath, record: record))
      }
      isVaultMissing = false
    } else {
      // The anti-rollback mark outlives the file, which covers a vault last used by a version
      // that didn't remember it.
      let mark = highWaterURL?.path(percentEncoded: false) ?? databasePath + ".hw"
      isVaultMissing =
        store.loadKnownVault()?.path == databasePath || FileManager.default.fileExists(atPath: mark)
    }
  }

  /// A log with changes in it, left where the vault was: the vault file was moved without it.
  var leftoverLogName: String? {
    let path = databasePath + "-wal"
    let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
    guard !FileManager.default.fileExists(atPath: databasePath), (size ?? 0) > 0 else { return nil }
    return (path as NSString).lastPathComponent
  }

  /// "Create a New Vault" where one has gone missing. Anything left of the old one is set aside
  /// first: SQLite would delete a log found beside a new database.
  func startOver(now: Date = .now) {
    let aside = databasePath + ".orphaned-\(Int(now.timeIntervalSince1970))"
    for suffix in ["-wal", "-shm"] {
      let from = databasePath + suffix
      guard FileManager.default.fileExists(atPath: from) else { continue }
      do {
        try FileManager.default.moveItem(atPath: from, toPath: aside + suffix)
      } catch {
        step = .failed("PassFort couldn't set the old vault's files aside: \(error.localizedDescription)")
        return
      }
    }
    store.save(knownVault: nil)
    isVaultMissing = false
  }

  // MARK: - Opening another

  /// A vault checked and ready to become the current one (`commit`).
  struct Opening: Equatable {
    let vault: RecentVault
    /// What its mark starts at: the furthest this Mac has seen this vault anywhere.
    let seen: UInt64
  }

  /// Look at the vault in `folder`, to be used where it is -- nothing is copied. A folder rather
  /// than the file, because SQLite keeps its log beside the database and the sandbox grants only
  /// what was picked. Changes nothing.
  ///
  /// - Returns: `nil` if that is the vault already open.
  /// - Throws: `AppError` saying why the folder won't do.
  func opening(folder: URL) throws -> Opening? {
    if let problem = checker.problem(with: folder) {
      throw AppError.locationNotAllowed(problem.message)
    }
    let scoped = folder.startAccessingSecurityScopedResource()
    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

    let file = try Self.vaultFile(in: folder)
    let path = VaultLocation.databasePath(inChosenFolder: folder, file: file)
    if isUsable, !isVaultMissing, path == databasePath { return nil }
    guard let info = VaultBackup.inspect(URL(fileURLWithPath: path)) else {
      throw AppError.locationNotAllowed("That vault can't be read.")
    }

    var record: VaultLocationRecord?
    if path != defaultDatabasePath {
      let known = recents.first { $0.databasePath == path && $0.vaultID == info.vaultID }?.record
      record = VaultLocationRecord(
        bookmark: try FolderDestination.makeBookmark(for: folder),
        path: folder.path(percentEncoded: false), file: file,
        mark: known.map(\.mark) ?? UUID().uuidString)
    }
    let vault = RecentVault(vaultID: info.vaultID, databasePath: path, record: record)
    return Opening(vault: vault, seen: try seen(info.vaultID))
  }

  /// The same for an Open Recent entry, following its folder if that moved.
  func opening(recent: RecentVault) throws -> Opening? {
    var vault = recent
    if let record = recent.record {
      let (resolution, current) = VaultLocation.resolve(record)
      guard case .custom(let custom) = resolution else {
        throw AppError.locationNotAllowed(
          "PassFort can't find that vault any more. Use Open Vault to find it.")
      }
      if let problem = checker.problem(with: custom.folder) {
        throw AppError.locationNotAllowed(problem.message)
      }
      vault.record = current
      vault.databasePath = custom.databasePath
    } else {
      vault.databasePath = defaultDatabasePath
    }
    if isUsable, !isVaultMissing, vault.databasePath == databasePath { return nil }
    guard let info = VaultBackup.inspect(URL(fileURLWithPath: vault.databasePath)) else {
      throw AppError.locationNotAllowed(
        "PassFort can't find that vault any more. Use Open Vault to find it.")
    }
    vault.vaultID = info.vaultID
    return Opening(vault: vault, seen: try seen(info.vaultID))
  }

  /// Point the app at `opening`. The caller has closed the current vault, and builds a new
  /// location from the store afterwards.
  func commit(_ opening: Opening) throws {
    // The app's own storage keeps its sidecar mark, which is already right for it.
    if let record = opening.vault.record {
      let mark = HighWaterMark(url: markURL(named: record.mark))
      try mark.write(opening.seen)
    }
    store.save(opening.vault.record)
    store.save(
      knownVault: KnownVault(path: opening.vault.databasePath, vaultID: opening.vault.vaultID))
    remember(opening.vault)
  }

  func forgetRecents() {
    recents = recents.filter { $0.databasePath == databasePath }
    store.save(recents: recents)
  }

  private func remember(_ vault: RecentVault) {
    let others = store.loadRecents().filter { !$0.sharesSlot(with: vault) }
    recents = Array(([vault] + others).prefix(10))
    store.save(recents: recents)
  }

  /// The highest mark held for `vaultID`, so an older copy of it opened elsewhere is still
  /// reported as one.
  private func seen(_ vaultID: UUID) throws -> UInt64 {
    var marks = try store.loadRecents().filter { $0.vaultID == vaultID }.map { try mark(of: $0).read() }
    if let known = store.loadKnownVault(), known.vaultID == vaultID {
      let old =
        known.path == defaultDatabasePath
        ? HighWaterMark(sidecarFor: known.path) : HighWaterMark(url: markURL(named: record?.mark))
      marks.append(try old.read())
    }
    return marks.max() ?? 0
  }

  /// The vault in `folder`, as a path relative to it: `vault.sqlite`, `PassFort/vault.sqlite`, or
  /// the one other vault file there. Backups don't count -- going back to one is a restore.
  private static func vaultFile(in folder: URL) throws -> String {
    func isVault(_ file: String) -> Bool {
      VaultDatabase.vaultExists(atPath: folder.appending(path: file).path(percentEncoded: false))
    }
    let usual = [VaultLocation.fileName, "\(VaultLocation.folderName)/\(VaultLocation.fileName)"]
    if let file = usual.first(where: isVault) { return file }

    let names = try FileManager.default.contentsOfDirectory(
      atPath: folder.path(percentEncoded: false))
    let vaults = names.filter {
      ["sqlite", "pfvault"].contains(($0 as NSString).pathExtension) && isVault($0)
    }
    let live = vaults.filter { VaultBackup.date(inFileName: $0) == nil }
    if live.count == 1, let file = live.first { return file }
    if live.count > 1 {
      throw AppError.locationNotAllowed(
        "There is more than one vault in that folder. Keep each vault in a folder of its own.")
    }
    throw AppError.locationNotAllowed(
      vaults.isEmpty
        ? "There is no PassFort vault in that folder."
        : "That folder holds backups. Use Restore from Backup instead.")
  }

  // MARK: - Moving

  /// Move the vault into `folder` (the vault goes in `<folder>/PassFort/`). The folder must be a
  /// local, unsynced, writable one. Holds the folder's security scope for the duration.
  func move(to folder: URL, _ hooks: Hooks) async {
    guard !isBusy, !needsRelaunch else { return }
    if let problem = checker.problem(with: folder) {
      step = .failed(problem.message)
      return
    }
    let scoped = folder.startAccessingSecurityScopedResource()
    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

    let record: VaultLocationRecord
    do {
      record = VaultLocationRecord(
        bookmark: try FolderDestination.makeBookmark(for: folder),
        path: folder.path(percentEncoded: false),
        mark: self.record?.mark ?? UUID().uuidString)
    } catch {
      step = .failed("PassFort couldn't remember that folder: \(error.localizedDescription)")
      return
    }
    await perform(
      to: VaultMover.Endpoint(
        databasePath: VaultLocation.databasePath(inChosenFolder: folder),
        highWaterURL: markURL(named: record.mark)),
      saving: record, hooks)
  }

  /// Move the vault back into the app's own storage.
  func useDefaultLocation(_ hooks: Hooks) async {
    guard !isBusy, !needsRelaunch, isCustom else { return }
    await perform(
      to: VaultMover.Endpoint(databasePath: defaultDatabasePath, highWaterURL: nil),
      saving: nil, hooks)
  }

  func dismiss() {
    if case .failed = step { step = .idle }
  }

  // MARK: - The move itself

  /// The endpoint the vault is at now; `nil` when it can't be read (an unplugged drive).
  private var currentEndpoint: VaultMover.Endpoint? {
    switch resolution {
    case .standard:
      return VaultMover.Endpoint(databasePath: defaultDatabasePath, highWaterURL: nil)
    case .custom(let custom):
      return VaultMover.Endpoint(
        databasePath: custom.databasePath, highWaterURL: markURL(named: custom.mark))
    case .unavailable:
      return nil
    }
  }

  /// Copy and verify, then switch the pointer, then retire the old files -- in that order, so a
  /// failure at any point before the switch leaves the old vault in place and still the one used.
  private func perform(
    to target: VaultMover.Endpoint, saving record: VaultLocationRecord?, _ hooks: Hooks
  ) async {
    if let reason = hooks.begin() {
      step = .failed(reason)
      return
    }
    step = .working
    await hooks.releaseVault()
    await Task.yield()  // let the released vault's connection close before its files move

    let source = currentEndpoint
    do {
      let copied = try await VaultMover.copy(from: source, to: target)
      store.save(record)  // the switch
      let kept = copied.info == nil ? nil : source.flatMap { VaultMover.retire($0) }
      let destination =
        (target.databasePath as NSString).abbreviatingWithTildeInPath
      step = .movedNeedsRelaunch(
        Moved(destination: destination, oldKeptAs: kept, replacedKeptAs: copied.replacedAside))
      // Backups stay paused and the vault stays locked: this process still points at the old place.
    } catch {
      hooks.abandon()
      step = .failed((error as? AppError)?.message ?? AppError.io(error.localizedDescription).message)
    }
  }
}
