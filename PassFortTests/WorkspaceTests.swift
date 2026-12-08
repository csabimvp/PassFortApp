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
    var standardName: String?
    func loadStandardName() -> String? { standardName }
    func save(standardName: String?) { self.standardName = standardName }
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
    let server = MemorySyncServer()

    func folder(_ name: String) throws -> URL {
      let folder = root.appending(path: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      return folder
    }

    @MainActor func workspace() throws -> Workspace {
      let defaults = try #require(UserDefaults(suiteName: suite))
      return Workspace(
        store: store, supportDirectory: root.appending(path: "support"),
        defaultDatabasePath: defaultPath,
        backup: {
          BackupModel(
            databasePath: $0, destination: FolderDestination(bookmarks: NoBookmarks()),
            bookmarks: NoBookmarks(), defaults: defaults)
        },
        makeModel: { [server] path, mark in
          AppModel(
            databasePath: path, highWaterURL: mark, syncAPI: { _ in server },
            device: DeviceIdentity(id: UUID(), name: "test"),
            trash: { try FileManager.default.removeItem(at: $0) })
        })
    }

    func packaged(_ folder: String, _ name: String) -> String {
      root.appending(path: "\(folder)/\(name).pfvault/vault.sqlite").path(percentEncoded: false)
    }

    func exists(_ path: String) -> Bool {
      FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false))
    }

    func remove() {
      try? FileManager.default.removeItem(at: root)
      UserDefaults().removePersistentDomain(forName: suite)
    }
  }

  private func makeFixture() throws -> Fixture {
    // Unsandboxed, as on CI, the temp folder is under /var, a link to /private/var, and a bookmark
    // comes back with the real path: start from that one so paths compare.
    let temp = FileManager.default.temporaryDirectory
    let real = try #require(temp.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
    let root = URL(filePath: real, directoryHint: .isDirectory)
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

    // And back, from Open Recent: each vault keeps its own mark, so neither looks rolled back.
    let recent = try #require(workspace.otherRecents.first)
    #expect(recent.databasePath == f.packaged("default", "My Vault"))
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
      databasePath: VaultPackage.resolve(f.defaultPath), password: password, deviceID: UUID())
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

    try VaultBackup.restore(from: backup, toDatabasePath: workspace.location.databasePath)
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

    #expect(workspace.location.displayName == "Keymaker")  // the vault's own name stays
    #expect(workspace.location.databasePath.hasSuffix("Work/Keymaker.pfvault/vault.sqlite"))
    #expect(workspace.model.state == .locked())
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
  }

  // MARK: - Vaults from before packages

  @Test func theFirstUnlockPutsTheVaultInANamedPackage() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 2)
    let workspace = try f.workspace()

    await workspace.model.unlock(password: password)

    #expect(workspace.model.state == .unlocked)
    #expect(workspace.model.summaries.count == 2)
    #expect(workspace.location.databasePath == f.packaged("default", "My Vault"))
    #expect(workspace.location.displayName == "My Vault")
    #expect(!f.exists("default/vault.sqlite") && !f.exists("default/vault.sqlite.hw"))
    #expect(workspace.notice?.contains("My Vault.pfvault") == true)
    #expect(workspace.generation == 0)  // no lock, nothing rebuilt
    #expect(workspace.location.recents.map(\.databasePath) == [workspace.location.databasePath])

    // The next launch finds it, and doesn't convert again.
    workspace.model.lock()
    let next = try f.workspace()
    await next.model.unlock(password: password)
    #expect(next.model.summaries.count == 2)
    #expect(next.notice == nil)
  }

  @Test func aVaultInAChosenFolderKeepsItsPlaceAndMark() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("Keymaker")
    try await makeVault(at: vaultFile(folder), writes: 3)
    try Data().write(to: folder.appending(path: "vault.sqlite.pre-move-old"))
    let workspace = try f.workspace()
    await workspace.open(folder: folder)
    let mark = workspace.location.highWaterURL

    await workspace.model.unlock(password: password)

    #expect(workspace.location.databasePath == f.packaged("Keymaker", "Keymaker"))
    #expect(workspace.location.highWaterURL == mark)
    #expect(!f.exists("Keymaker/vault.sqlite"))
    #expect(f.exists("Keymaker/vault.sqlite.pre-move-old"))  // older copies are left alone
    // The command line's old path still leads there.
    #expect(VaultPackage.resolve(vaultFile(folder)) == f.packaged("Keymaker", "Keymaker"))
  }

  @Test func aWrongPasswordChangesNothing() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let workspace = try f.workspace()

    await workspace.model.unlock(password: Data("wrong".utf8))

    #expect(f.exists("default/vault.sqlite") && !f.exists("default/My Vault.pfvault"))
  }

  @Test func aNewVaultIsAPackageFromTheStart() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let workspace = try f.workspace()

    #expect(
      await workspace.model.createVault(password: password, recovery: false, name: "Work") == nil)

    #expect(workspace.location.databasePath == f.packaged("default", "Work"))
    #expect(workspace.model.state == .unlocked)
    #expect(!f.exists("default/vault.sqlite"))
  }

  @Test func renamingRenamesTheItem() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("Keymaker")
    try await makeVault(at: vaultFile(folder), writes: 2)
    let workspace = try f.workspace()
    await workspace.open(folder: folder)
    await workspace.model.unlock(password: password)
    #expect(workspace.canRename)

    await workspace.rename(to: "Personal")

    #expect(workspace.openError == nil)
    #expect(workspace.location.databasePath == f.packaged("Keymaker", "Personal"))
    #expect(workspace.model.state == .locked())
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
    #expect(workspace.otherRecents.allSatisfy { !$0.databasePath.contains("Keymaker") })

    await workspace.rename(to: "a/b")
    #expect(workspace.openError != nil)
    #expect(workspace.location.databasePath == f.packaged("Keymaker", "Personal"))
  }

  @Test func aPackageRenamedInFinderIsFollowed() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("Keymaker")
    try await makeVault(at: vaultFile(folder), writes: 2)
    let workspace = try f.workspace()
    await workspace.open(folder: folder)
    await workspace.model.unlock(password: password)

    try FileManager.default.moveItem(
      at: folder.appending(path: "Keymaker.pfvault"), to: folder.appending(path: "Home.pfvault"))
    await workspace.refresh()

    #expect(workspace.location.displayName == "Home")
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
  }

  @Test func aPackageCanBeOpenedOnItsOwn() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("elsewhere")
    let package = folder.appending(path: "Shared.pfvault")
    try await makeVault(at: VaultPackage.databasePath(in: package), writes: 1)
    let workspace = try f.workspace()

    await workspace.open(folder: package)

    #expect(workspace.openError == nil)
    #expect(workspace.location.displayName == "Shared")
    #expect(workspace.location.needsFolderAccess)  // the sandbox grants the package only
  }

  // MARK: - New vaults

  @Test func aNewVaultSitsBesideTheCurrentOneWhichIsNotTouched() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 2)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)
    let first = workspace.model

    let error = await workspace.createVault(
      named: "Work", in: nil, password: Data("another one".utf8), recovery: false)

    #expect(error == nil)
    #expect(first.state == .locked())
    #expect(workspace.location.databasePath == f.packaged("default", "Work"))
    #expect(workspace.model.state == .unlocked && workspace.model.summaries.isEmpty)
    #expect(f.exists("default/My Vault.pfvault"))

    // Both are in Open Recent, and the first is as it was left.
    let recent = try #require(workspace.otherRecents.first)
    #expect(recent.databasePath == f.packaged("default", "My Vault"))
    await workspace.open(recent)
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
    // And the next launch stays on it.
    #expect(try f.workspace().location.displayName == "My Vault")
  }

  @Test func aNewVaultCanGoInAChosenFolderEvenWhileLocked() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 1)
    let workspace = try f.workspace()
    let folder = try f.folder("elsewhere")

    #expect(
      await workspace.createVault(named: "Home", in: folder, password: password, recovery: true)
        == nil)

    guard case .showingRecoveryKey = workspace.model.state else {
      Issue.record("expected the recovery key, got \(workspace.model.state)")
      return
    }
    #expect(workspace.location.databasePath == f.packaged("elsewhere", "Home"))
    await workspace.model.confirmRecoveryKeyShown()
    workspace.model.lock()
    let next = try f.workspace()
    await next.model.unlock(password: password)
    #expect(next.model.state == .unlocked)
  }

  @Test func aNameAlreadyInUseIsRefused() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.packaged("default", "Work"), writes: 1)
    let workspace = try f.workspace()

    let error = await workspace.createVault(
      named: "Work", in: nil, password: password, recovery: false)

    #expect(error != nil)
    #expect(Vault.exists(databasePath: f.packaged("default", "Work")))
  }

  @Test func joiningMakesASeparateVaultAndAFailedJoinLeavesNothing() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let endpoint = try #require(URL(string: "http://localhost:7071/api/v1"))
    try await makeVault(at: f.defaultPath, writes: 1)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)
    let sync = try #require(workspace.model.sync)
    let vaultID = try await sync.enable(
      endpoint: endpoint, enrollSecret: MemorySyncServer.enrollSecret)
    await sync.syncNow()

    let wrong = await workspace.joinVault(
      named: "Copy", in: nil, endpoint: endpoint, vaultID: vaultID, password: Data("no".utf8))
    #expect(wrong == .wrongPassword)
    #expect(!f.exists("default/Copy.pfvault"))
    #expect(workspace.location.displayName == "My Vault")

    let error = await workspace.joinVault(
      named: "Copy", in: nil, endpoint: endpoint, vaultID: vaultID, password: password)
    #expect(error == nil)
    await workspace.model.sync?.syncNow()
    #expect(workspace.location.displayName == "Copy")
    #expect(workspace.model.summaries.count == 1)
    #expect(f.exists("default/My Vault.pfvault"))
  }

  @Test func movingCarriesOnWithoutARestart() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 2)
    let workspace = try f.workspace()
    await workspace.model.unlock(password: password)

    await workspace.move(to: try f.folder("chosen"))

    #expect(workspace.location.databasePath == f.packaged("chosen", "My Vault"))
    #expect(workspace.model.state == .locked())
    #expect(!workspace.backup.isPaused)
    await workspace.model.unlock(password: password)
    #expect(workspace.model.summaries.count == 2)
  }

  @Test func aPackageOpenedOnItsOwnIsRenamedOnceItsFolderIsGiven() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("elsewhere")
    let package = folder.appending(path: "Shared.pfvault")
    try await makeVault(at: VaultPackage.databasePath(in: package), writes: 1)
    let workspace = try f.workspace()
    await workspace.open(folder: package)
    #expect(workspace.location.needsFolderAccess)

    #expect(!workspace.grant(folder: f.root))  // not the folder it is in
    #expect(workspace.grant(folder: folder))
    await workspace.rename(to: "Ours")

    #expect(workspace.openError == nil)
    #expect(workspace.location.databasePath == f.packaged("elsewhere", "Ours"))
  }

  @Test func theCommandForTheCLIQuotesItsPath() {
    #expect(
      VaultCommand.add(name: "My Vault", path: "/a/it's here.pfvault")
        == "passfort-cli vault add my-vault '/a/it'\\''s here.pfvault' --replace --default")
  }

  /// Regression: restoring over a package hid the replaced vault inside it.
  @Test func aRestoreKeepsTheReplacedVaultBesideThePackage() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let path = f.packaged("here", "Home")
    try await makeVault(at: path, writes: 1)
    let backup = try f.folder("backup").appending(path: "b.sqlite")
    try VaultBackup.create(databasePath: path, to: backup)

    let aside = try #require(try VaultBackup.restore(from: backup, toDatabasePath: path))

    let kept = aside.path(percentEncoded: false)
    #expect(kept.contains("/here/Home (before restore "))
    #expect(Vault.exists(databasePath: kept) && Vault.exists(databasePath: path))
    #expect(VaultPackage.packages(in: f.root.appending(path: "here")) == ["Home.pfvault"])
    #expect(VaultLocationModel.shown(path).hasSuffix("/here/Home.pfvault"))
  }

  @Test func namesComeFromTheFolderOrTheFile() {
    func name(_ path: String) -> String {
      VaultLocation.displayName(databasePath: path, defaultDatabasePath: "/app/PassFort/vault.sqlite")
    }
    #expect(name("/app/PassFort/vault.sqlite") == "My Vault")
    #expect(name("/Users/me/vaults/Home.pfvault/vault.sqlite") == "Home")
    #expect(name("/Users/me/vaults/Keymaker/vault.sqlite") == "Keymaker")
    #expect(name("/Volumes/X/Stuff/PassFort/vault.sqlite") == "Stuff")
    #expect(name("/Users/me/vaults/Work.sqlite") == "Work")
  }
}
