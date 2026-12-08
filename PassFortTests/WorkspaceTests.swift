import Foundation
import PassFortCrypto
import PassFortVault
import Testing

@testable import PassFort

/// Switching between vaults while the app runs, and noticing what another program did to one.
@MainActor
struct WorkspaceTests {

  private let params = KdfParameters(
    kdfID: 1, memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(count: 16))
  private let password = Data("correct horse".utf8)

  private final class MemoryStore: VaultLocationStore, @unchecked Sendable {
    private let lock = NSLock()
    private var record: VaultLocationRecord?
    private var known: KnownVault?
    private var recents: [RecentVault] = []
    func load() -> VaultLocationRecord? { lock.withLock { record } }
    func save(_ record: VaultLocationRecord?) { lock.withLock { self.record = record } }
    func loadKnownVault() -> KnownVault? { lock.withLock { known } }
    func save(knownVault: KnownVault?) { lock.withLock { known = knownVault } }
    func loadRecents() -> [RecentVault] { lock.withLock { recents } }
    func save(recents: [RecentVault]) { lock.withLock { self.recents = recents } }
  }

  private struct NoBookmarks: BookmarkStore {
    func load() -> Data? { nil }
    func save(_ bookmark: Data?) {}
  }

  private struct Fixture {
    let root: URL
    let defaultPath: String
    let store = MemoryStore()
    let suite = "pf-ws-\(UUID().uuidString)"

    func folder(_ name: String) throws -> URL {
      let folder = root.appending(path: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      return folder
    }

    @MainActor func workspace() throws -> Workspace {
      let defaults = try #require(UserDefaults(suiteName: suite))
      return Workspace(
        store: store, supportDirectory: root.appending(path: "support"),
        defaultDatabasePath: defaultPath
      ) {
        BackupModel(
          databasePath: $0, destination: FolderDestination(bookmarks: NoBookmarks()),
          bookmarks: NoBookmarks(), defaults: defaults)
      }
    }

    func remove() {
      try? FileManager.default.removeItem(at: root)
      UserDefaults().removePersistentDomain(forName: suite)
    }
  }

  private func makeFixture() throws -> Fixture {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "pf-ws-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return Fixture(
      root: root, defaultPath: root.appending(path: "default/vault.sqlite").path(percentEncoded: false))
  }

  @discardableResult
  private func makeVault(at path: String, writes: Int) async throws -> VaultRepository {
    let repo = try await Vault.create(
      databasePath: path, password: password, params: params, deviceID: VaultService.deviceID)
    for i in 0..<writes {
      _ = try await repo.create(AccountPayload(title: "acct-\(i)", username: "u", password: "p"))
    }
    return repo
  }

  private func vaultFile(_ folder: URL) -> String {
    folder.appending(path: "vault.sqlite").path(percentEncoded: false)
  }

  @Test func openingAnotherVaultLocksThisOneAndMovesNothing() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let folder = try f.folder("Keymaker")
    try await makeVault(at: vaultFile(folder), writes: 3)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)
    let first = workspace.model

    await workspace.open(folder: folder)

    #expect(workspace.openError == nil)
    #expect(first.state == .locked() && first.repo == nil)
    #expect(workspace.model.state == .locked())
    #expect(workspace.location.displayName == "Keymaker")
    #expect(workspace.generation == 1)
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 3)
    #expect(FileManager.default.fileExists(atPath: f.defaultPath))

    // And back, from Open Recent: each vault keeps its own mark, so neither looks rolled back.
    let recent = try #require(workspace.otherRecents.first)
    #expect(recent.databasePath == f.defaultPath)
    await workspace.open(recent)
    await workspace.model.unlock(password: password)
    #expect(workspace.model.state == .unlocked)
    #expect(workspace.model.summaries.count == 1)
  }

  @Test func aFolderWithNoVaultLeavesThisOneOpen() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)

    await workspace.open(folder: try f.folder("empty"))

    #expect(workspace.openError?.contains("no PassFort vault") == true)
    #expect(workspace.model.state == .unlocked)
    #expect(workspace.generation == 0)
  }

  @Test func anOlderCopyOfAVaultIsStillReportedAsOne() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let repo = try await makeVault(at: f.defaultPath, writes: 1)
    let old = try f.folder("old copy")
    try VaultBackup.create(databasePath: f.defaultPath, to: URL(fileURLWithPath: vaultFile(old)))
    _ = try await repo.create(AccountPayload(title: "later", username: "u", password: "p"))
    let workspace = try f.workspace()

    await workspace.open(folder: old)
    await workspace.model.unlock(password: password)

    guard case .locked(.rolledBack?) = workspace.model.state else {
      Issue.record("expected a rollback warning, got \(workspace.model.state)")
      return
    }
  }

  @Test func writesFromAnotherProgramShowUp() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)
    let before = workspace.model.writeCounter
    let cli = try await Vault.unlock(
      databasePath: f.defaultPath, password: password, deviceID: UUID())
    _ = try await cli.create(AccountPayload(title: "from the cli", username: "u", password: "p"))

    await workspace.refresh()

    #expect(workspace.model.summaries.count == 2)
    #expect(workspace.model.writeCounter != before)
  }

  @Test func aFileReplacedUnderTheOpenVaultLocksIt() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let backup = try f.folder("backup").appending(path: "b.sqlite")
    try VaultBackup.create(databasePath: f.defaultPath, to: backup)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)

    try VaultBackup.restore(from: backup, toDatabasePath: f.defaultPath)
    await workspace.refresh()

    #expect(workspace.model.state == .locked())
  }

  @Test func aFolderRenamedWhileOpenIsFollowed() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("Keymaker")
    try await makeVault(at: vaultFile(folder), writes: 2)
    let workspace = try f.workspace()
    await workspace.open(folder: folder)
    await workspace.model.unlock(password: password)

    let renamed = f.root.appending(path: "Work", directoryHint: .isDirectory)
    try FileManager.default.moveItem(at: folder, to: renamed)
    await workspace.refresh()

    #expect(workspace.location.displayName == "Work")
    #expect(workspace.model.state == .locked())
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
  }

  @Test func namesComeFromTheFolderOrTheFile() {
    func name(_ path: String) -> String {
      VaultLocation.displayName(databasePath: path, defaultDatabasePath: "/app/PassFort/vault.sqlite")
    }
    #expect(name("/app/PassFort/vault.sqlite") == "Default Vault")
    #expect(name("/Users/me/vaults/Keymaker/vault.sqlite") == "Keymaker")
    #expect(name("/Volumes/X/Stuff/PassFort/vault.sqlite") == "Stuff")
    #expect(name("/Users/me/vaults/Work.sqlite") == "Work")
  }
}
