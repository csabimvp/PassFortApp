import Foundation
import GRDB
import PassFortCrypto
import Testing

@testable import PassFortVault

/// A vault file moved or copied without its `-wal`/`-shm`, and two connections on one file.
struct VaultFileOnItsOwnTests {

  private let params = KdfParameters(
    kdfID: 1, memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(count: 16))
  private let password = Data("correct horse".utf8)

  private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "pf-alone-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// A vault at `path`, closed with its log folded in and removed: one file, still in WAL mode.
  private func makeLoneVault(at path: String) async throws {
    do {
      _ = try await Vault.create(
        databasePath: path, password: password, params: params, deviceID: UUID())
    }
    let queue = try DatabaseQueue(path: path)
    try await queue.writeWithoutTransaction { db in
      _ = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
    }
    try queue.close()
    // macOS's SQLite keeps both after closing; Linux's may already have removed them.
    for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
  }

  @Test func aVaultFileWithoutItsLogIsStillAVault() async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = folder.appending(path: "original.sqlite").path(percentEncoded: false)
    try await makeLoneVault(at: original)
    let moved = folder.appending(path: "moved.sqlite").path(percentEncoded: false)
    try FileManager.default.copyItem(atPath: original, toPath: moved)
    #expect(!FileManager.default.fileExists(atPath: moved + "-shm"))

    #expect(Vault.exists(databasePath: moved))
    #expect(VaultBackup.inspect(URL(fileURLWithPath: moved)) != nil)
  }

  @Test func lookingForAVaultNeverCreatesOne() throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let missing = folder.appending(path: "nothing.sqlite").path(percentEncoded: false)
    let text = folder.appending(path: "notes.sqlite")
    try Data("not a database".utf8).write(to: text)

    #expect(!Vault.exists(databasePath: missing))
    #expect(!FileManager.default.fileExists(atPath: missing))
    #expect(!Vault.exists(databasePath: text.path(percentEncoded: false)))
    #expect(try Data(contentsOf: text) == Data("not a database".utf8))
  }

  @Test func aWriteWaitsForAnotherConnectionsCommit() async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appending(path: "vault.sqlite").path(percentEncoded: false)
    let first = try VaultDatabase(path: path)
    let second = try VaultDatabase(path: path)
    let (holding, signal) = AsyncStream.makeStream(of: Void.self)

    async let held: Void = first.dbQueue.write { db in
      try VaultMeta.write(db, .vaultVersion, Data(count: 8))
      signal.yield()
      Thread.sleep(forTimeInterval: 0.3)
    }
    for await _ in holding { break }
    try await second.dbQueue.write { db in try VaultMeta.write(db, .manifestMAC, Data([1])) }
    try await held
  }
}
