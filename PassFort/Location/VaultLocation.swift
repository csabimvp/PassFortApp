import Foundation
import PassFortVault

/// Why a folder can't hold the live vault. Network drives and synced folders are refused outright:
/// SQLite's write-ahead log needs shared memory and reliable file locks, and a sync client
/// rewriting the files under an open database corrupts it. (Both remain fine *backup* destinations,
/// which only ever receive finished single files.)
nonisolated enum LocationProblem: Equatable, Sendable {
  case notAFolder
  case notWritable
  case networkVolume
  case cloudSynced

  var message: String {
    switch self {
    case .notAFolder:
      return "That isn't a folder."
    case .notWritable:
      return "PassFort can't write to that folder."
    case .networkVolume:
      return
        "That folder is on a network drive. A vault kept there can be corrupted by network "
        + "hiccups. Keep it on this Mac or an attached drive, and use the network drive for backups."
    case .cloudSynced:
      return
        "That folder is synced by iCloud, Dropbox or a similar service, which can corrupt a vault "
        + "that is open. Choose a folder that isn't synced."
    }
  }
}

/// A seam so tests can pretend a folder is on a network drive.
nonisolated protocol FolderChecking: Sendable {
  func problem(with folder: URL) -> LocationProblem?
}

nonisolated struct SystemFolderChecker: FolderChecking {
  /// File-provider and iCloud locations. Matching is on the symlink-resolved path.
  static func isCloudSynced(path: String) -> Bool {
    let lowered = path.lowercased()
    return ["/library/cloudstorage/", "/library/mobile documents/", "/com~apple~clouddocs"]
      .contains { lowered.contains($0) }
  }

  func problem(with folder: URL) -> LocationProblem? {
    let resolved = folder.resolvingSymlinksInPath()
    let path = resolved.path(percentEncoded: false)

    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
    else { return .notAFolder }
    guard FileManager.default.isWritableFile(atPath: path) else { return .notWritable }

    let values = try? resolved.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
    if values?.volumeIsLocal == false { return .networkVolume }
    if Self.isCloudSynced(path: path) || values?.isUbiquitousItem == true { return .cloudSynced }
    return nil
  }
}

/// What is remembered about a user-chosen vault folder: the bookmark that reopens it after a
/// relaunch, and its path for messages when the bookmark can no longer be resolved.
nonisolated struct VaultLocationRecord: Codable, Equatable, Sendable {
  let bookmark: Data
  let path: String
  /// The database's path inside the folder, for a vault that was located where it already was.
  /// `nil` -- every record written by a move -- is `PassFort/vault.sqlite`.
  var file: String?
  /// Which anti-rollback mark is this vault's, under `marks/` in the app's storage. `nil` is
  /// `location.hw`, the single mark of earlier versions.
  var mark: String?
}

/// A vault the app has opened, for Open Recent. `record` is `nil` for the app's own storage.
nonisolated struct RecentVault: Codable, Equatable, Sendable {
  var vaultID: UUID
  var databasePath: String
  var record: VaultLocationRecord?

  /// Two entries with the same slot are the same vault's, so only one of them is kept.
  func sharesSlot(with other: RecentVault) -> Bool {
    if databasePath == other.databasePath { return true }
    switch (record, other.record) {
    case (nil, nil): return vaultID == other.vaultID  // renamed, or made into a package
    case (let a?, let b?): return a.mark == b.mark
    default: return false
    }
  }
}

/// The vault last seen at the current path: where it was, and which one. What tells "your vault is
/// gone" apart from a first run, and lets Locate recognise the same vault somewhere else.
nonisolated struct KnownVault: Codable, Equatable, Sendable {
  let path: String
  let vaultID: UUID
}

nonisolated protocol VaultLocationStore: Sendable {
  func load() -> VaultLocationRecord?
  func save(_ record: VaultLocationRecord?)
  func loadKnownVault() -> KnownVault?
  func save(knownVault: KnownVault?)
  func loadRecents() -> [RecentVault]
  func save(recents: [RecentVault])
  /// The name of the package in the app's own storage; `nil` until there is one.
  func loadStandardName() -> String?
  func save(standardName: String?)
}

nonisolated struct UserDefaultsVaultLocationStore: VaultLocationStore {
  static let key = "vault.location"
  static let knownKey = "vault.known"
  static let recentsKey = "vault.recents"
  static let standardNameKey = "vault.standardName"
  /// `UserDefaults` is documented as thread-safe; it just isn't annotated `Sendable`.
  nonisolated(unsafe) private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  func load() -> VaultLocationRecord? {
    defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(VaultLocationRecord.self, from: $0) }
  }

  func save(_ record: VaultLocationRecord?) {
    if let record, let data = try? JSONEncoder().encode(record) {
      defaults.set(data, forKey: Self.key)
    } else {
      defaults.removeObject(forKey: Self.key)
    }
  }

  func loadKnownVault() -> KnownVault? {
    defaults.data(forKey: Self.knownKey).flatMap { try? JSONDecoder().decode(KnownVault.self, from: $0) }
  }

  func save(knownVault: KnownVault?) {
    if let knownVault, let data = try? JSONEncoder().encode(knownVault) {
      defaults.set(data, forKey: Self.knownKey)
    } else {
      defaults.removeObject(forKey: Self.knownKey)
    }
  }

  func loadRecents() -> [RecentVault] {
    defaults.data(forKey: Self.recentsKey)
      .flatMap { try? JSONDecoder().decode([RecentVault].self, from: $0) } ?? []
  }

  func loadStandardName() -> String? { defaults.string(forKey: Self.standardNameKey) }

  func save(standardName: String?) { defaults.set(standardName, forKey: Self.standardNameKey) }

  func save(recents: [RecentVault]) {
    if let data = try? JSONEncoder().encode(recents) { defaults.set(data, forKey: Self.recentsKey) }
  }
}

/// Where the live vault lives: the app's own storage (the default), or a folder the user chose.
nonisolated enum VaultLocation {
  static let folderName = "PassFort"
  static let fileName = "vault.sqlite"

  /// A vault in a chosen folder: its database path and the folder the user picked.
  struct Custom: Equatable, Sendable {
    let folder: URL
    let databasePath: String
    var mark: String? = nil
  }

  enum Resolution: Equatable, Sendable {
    /// Application Support, as before. No bookmark is stored.
    case standard
    case custom(Custom)
    /// A folder was chosen but can't be reached now (an unplugged drive, a deleted folder). This is
    /// never treated as "no vault": the app must not offer to create a new one.
    case unavailable(path: String, reason: String)
  }

  /// `<chosen>/PassFort/vault.sqlite`. The subfolder keeps the database, its `-wal`/`-shm` and
  /// the Spotlight marker from cluttering whatever folder was picked (an external drive's root).
  /// A located vault says where it is in the folder instead (`VaultLocationRecord.file`).
  static func databasePath(inChosenFolder folder: URL, file: String? = nil) -> String {
    folder.appending(path: file ?? "\(folderName)/\(fileName)").path(percentEncoded: false)
  }

  /// A bookmark follows its folder into the Trash; a vault there must not open as if nothing
  /// happened, only to disappear when the Trash is emptied.
  static func isInTrash(_ path: String) -> Bool {
    path.contains("/.Trash/") || path.contains("/.Trashes/")
  }

  /// The anti-rollback mark for a vault in a chosen folder: in the app's own storage, never beside
  /// the vault. Beside it, a restored old copy of the folder would restore an old mark with it and
  /// defeat the check.
  static func customHighWaterURL(supportDirectory: URL = .applicationSupportDirectory) -> URL {
    supportDirectory.appending(path: folderName, directoryHint: .isDirectory)
      .appending(path: "location.hw")
  }

  /// A vault's mark in the app's own storage (`VaultLocationRecord.mark`).
  static func markURL(named name: String?, supportDirectory: URL = .applicationSupportDirectory) -> URL {
    guard let name else { return customHighWaterURL(supportDirectory: supportDirectory) }
    return supportDirectory.appending(path: folderName, directoryHint: .isDirectory)
      .appending(path: "marks/\(name).hw")
  }

  /// Where the vault in the app's own storage is. `bare` is `PassFort/vault.sqlite`, where earlier
  /// versions kept it; `name` the package it has been in since. A named package that is missing is
  /// still the answer, so it is reported as gone rather than as a first run.
  static func standardDatabasePath(bare: String, name: String?) -> String {
    let folder = URL(fileURLWithPath: bare).deletingLastPathComponent()
    if let name {
      return VaultPackage.databasePath(
        in: folder.appending(path: "\(name).\(VaultPackage.fileExtension)"))
    }
    if FileManager.default.fileExists(atPath: bare) { return bare }
    // The preference that named it is lost: the only package there is the vault.
    let packages = VaultPackage.packages(in: folder)
    guard packages.count == 1 else { return bare }
    return VaultPackage.databasePath(in: folder.appending(path: packages[0]))
  }

  /// A vault's name: its package's. A bare file, from before packages, is called after the folder
  /// it is in, or its file name when that says more than `vault`.
  static func displayName(databasePath: String, defaultDatabasePath: String) -> String {
    if let name = VaultPackage.name(ofDatabase: databasePath) { return name }
    if databasePath == defaultDatabasePath { return "My Vault" }
    var url = URL(fileURLWithPath: databasePath).deletingPathExtension()
    guard url.lastPathComponent == "vault" else { return url.lastPathComponent }
    url.deleteLastPathComponent()
    if url.lastPathComponent == folderName { url.deleteLastPathComponent() }
    return url.lastPathComponent
  }

  /// Decide where the vault is: at launch, and again when another one is opened.
  static func resolveAtLaunch(
    store: any VaultLocationStore = UserDefaultsVaultLocationStore()
  ) -> Resolution {
    guard let record = store.load() else { return .standard }
    let (resolution, current) = resolve(record)
    if current != record { store.save(current) }
    return resolution
  }

  /// `file`, or where its package went if it was renamed inside the folder: the only package
  /// beside where it was.
  private static func following(_ file: String?, in folder: URL) -> String? {
    guard let file, VaultPackage.name(ofDatabase: databasePath(inChosenFolder: folder, file: file)) != nil,
      !FileManager.default.fileExists(atPath: databasePath(inChosenFolder: folder, file: file))
    else { return file }
    var parts = file.split(separator: "/").map(String.init)
    // A bookmark on the package itself follows a rename without help.
    guard parts.count > 1 else { return file }
    parts.removeLast(2)
    let parent = parts.reduce(folder) { $0.appending(path: $1) }
    let packages = VaultPackage.packages(in: parent)
    guard packages.count == 1 else { return file }
    return (parts + [packages[0], VaultPackage.databaseName]).joined(separator: "/")
  }

  /// Find the folder `record` points at. This resolves the bookmark and **opens its security scope
  /// and deliberately never closes it**: the database's `-wal`/`-shm` files live in that folder for
  /// as long as the app may use it.
  ///
  /// - Returns: the record too, with its bookmark renewed if the folder had moved.
  static func resolve(_ record: VaultLocationRecord) -> (Resolution, VaultLocationRecord) {
    let missing = databasePath(inChosenFolder: URL(fileURLWithPath: record.path), file: record.file)

    var stale = false
    guard
      let folder = try? URL(
        resolvingBookmarkData: record.bookmark, options: .withSecurityScope, relativeTo: nil,
        bookmarkDataIsStale: &stale)
    else {
      return (.unavailable(path: missing, reason: "PassFort can't find “\(record.path)”."), record)
    }
    _ = folder.startAccessingSecurityScopedResource()

    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      let reason = "“\(folder.lastPathComponent)” isn't available. Is the drive connected?"
      return (.unavailable(path: missing, reason: reason), record)
    }
    if isInTrash(folder.path(percentEncoded: false)) {
      let reason = "“\(folder.lastPathComponent)” is in the Trash."
      return (.unavailable(path: missing, reason: reason), record)
    }

    var current = record
    if stale, let fresh = try? FolderDestination.makeBookmark(for: folder) {
      current = VaultLocationRecord(
        bookmark: fresh, path: folder.path(percentEncoded: false), file: record.file,
        mark: record.mark)
    }
    current.file = following(record.file, in: folder)
    let path = databasePath(inChosenFolder: folder, file: current.file)
    return (.custom(Custom(folder: folder, databasePath: path, mark: record.mark)), current)
  }
}
