import Foundation
import GRDB

/// The vault's SQLite database: one serialized connection (`DatabaseQueue`),
/// write-ahead logging, `synchronous = FULL`, and a `0600` file (architecture
/// §8.2). Every read and write in `PassFortVault` goes through this one queue,
/// so there is never a concurrent-writer problem to reason about.
public struct VaultDatabase: Sendable {
  let dbQueue: DatabaseQueue

  public init(path: String) throws {
    try Self.prepareDirectory(for: path)

    var config = Configuration()
    // The app and the CLI may hold the same file: wait for the other's commit instead of failing
    // at once. A write that lost the race is still refused by `VaultRepository` (`staleWrite`).
    config.busyMode = .timeout(5)
    config.prepareDatabase { db in
      // WAL: a crash mid-write leaves the main file intact; readers never block
      // a writer. FULL: fsync at every commit, so a returned write survives a
      // power cut -- the mid-write kill test (Phase 7) proves this holds with
      // the manifest update.
      try db.execute(sql: "PRAGMA journal_mode = WAL")
      try db.execute(sql: "PRAGMA synchronous = FULL")
      try db.execute(sql: "PRAGMA foreign_keys = ON")
    }
    dbQueue = try DatabaseQueue(path: path, configuration: config)

    try Self.restrictPermissions(path: path)
    try Self.migrator.migrate(dbQueue)
  }

  /// Open an existing vault file **read-only**, for a vault this process only reads from (an
  /// import source, `VaultImport`): no directory set-up, no chmod, no migration, and SQLite
  /// refuses any write. Check `hasCurrentSchema` before reading rows.
  init(readOnlyAt path: String) throws {
    var config = Configuration()
    config.readonly = true
    dbQueue = try DatabaseQueue(path: path, configuration: config)
  }

  /// True if the file has run exactly this build's migrations -- not fewer (an older vault that
  /// `init(path:)` would migrate), not more (one written by a later build).
  var hasCurrentSchema: Bool {
    get throws {
      try dbQueue.read { db in
        try Self.migrator.hasCompletedMigrations(db) && !Self.migrator.hasBeenSuperseded(db)
      }
    }
  }
}

// MARK: - Location and hardening

extension VaultDatabase {
  /// `~/Library/Application Support/PassFort/vault.sqlite` (§8.2); on Linux, the same under the
  /// XDG data home.
  public static var defaultPath: String {
    PlatformPaths.applicationSupport
      .appending(path: "PassFort/vault.sqlite")
      .path(percentEncoded: false)
  }

  private static func prepareDirectory(for path: String) throws {
    // A bare filename ("vault.sqlite") has no directory component -- that means
    // the current directory (which already exists), not "" (which
    // `createDirectory` rejects). Only create-and-lock-down a parent we were
    // actually given; never chmod an existing directory like the CWD or $HOME.
    let parent = (path as NSString).deletingLastPathComponent
    let dir = parent.isEmpty ? FileManager.default.currentDirectoryPath : parent
    if !parent.isEmpty, !FileManager.default.fileExists(atPath: parent) {
      try FileManager.default.createDirectory(
        atPath: parent, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }

    // Keep the vault out of Spotlight (§8.2).
    let marker = (dir as NSString).appendingPathComponent(".metadata_never_index")
    if !FileManager.default.fileExists(atPath: marker) {
      FileManager.default.createFile(atPath: marker, contents: nil)
    }
  }

  /// Does an initialised vault (a §5.3 header row) already exist at `path`? Runs
  /// one query — it never creates the schema, so a non-vault file at this path is
  /// left untouched. Backs the M3 first-run check (`Vault.exists`).
  public static func vaultExists(atPath path: String) -> Bool {
    guard let queue = openForInspection(atPath: path) else { return false }
    return (try? queue.read { db in try VaultMeta.read(db, .header) != nil }) ?? false
  }

  /// A connection for looking at an existing file without migrating it: read-only when SQLite
  /// allows it. A WAL-mode database with no `-shm` beside it -- a vault file copied or moved on
  /// its own, or closed by a build of SQLite that removes the log -- can't be opened read-only,
  /// so that one case opens read-write. `nil` if there is no readable database at `path`; a
  /// missing file is never created.
  static func openForInspection(atPath path: String) -> DatabaseQueue? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    for readonly in [true, false] {
      var config = Configuration()
      config.readonly = readonly
      config.busyMode = .timeout(5)
      guard let queue = try? DatabaseQueue(path: path, configuration: config),
        (try? queue.read { db in try Int.fetchOne(db, sql: "PRAGMA schema_version") }) != nil
      else { continue }
      return queue
    }
    return nil
  }

  private static func restrictPermissions(path: String) throws {
    for suffix in ["", "-wal", "-shm"] {
      let sidecar = path + suffix
      guard FileManager.default.fileExists(atPath: sidecar) else { continue }
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: sidecar)
    }
  }
}
