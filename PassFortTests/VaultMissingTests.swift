import Foundation
import PassFortCrypto
import PassFortVault
import Testing

@testable import PassFort

/// A vault moved or deleted outside the app is not a first run, and can be found again.
@MainActor
struct VaultMissingTests {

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
    func load() -> VaultLocationRecord? { lock.withLock { record } }
    func save(_ record: VaultLocationRecord?) { lock.withLock { self.record = record } }
    func loadKnownVault() -> KnownVault? { lock.withLock { known } }
    func save(knownVault: KnownVault?) { lock.withLock { known = knownVault } }
    private var recents: [RecentVault] = []
    func loadRecents() -> [RecentVault] { lock.withLock { recents } }
    func save(recents: [RecentVault]) { lock.withLock { self.recents = recents } }
  }

  private struct Fixture {
    let root: URL
    let support: URL
    let defaultPath: String
    let store = MemoryStore()

    var mark: URL { VaultLocation.customHighWaterURL(supportDirectory: support) }

    func folder(_ name: String) throws -> URL {
      let folder = root.appending(path: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      return folder
    }

    @MainActor func model(_ resolution: VaultLocation.Resolution = .standard) -> VaultLocationModel {
      VaultLocationModel(
        resolution: resolution, store: store, supportDirectory: support,
        defaultDatabasePath: defaultPath)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private func makeFixture() throws -> Fixture {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "pf-missing-\(UUID().uuidString)", directoryHint: .isDirectory)
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    return Fixture(
      root: root, support: support,
      defaultPath: root.appending(path: "default/vault.sqlite").path(percentEncoded: false))
  }

  private func makeVault(at path: String, writes: Int = 1) async throws {
    let repo = try await Vault.create(
      databasePath: path, password: password, params: params, deviceID: VaultService.deviceID)
    for i in 0..<writes {
      _ = try await repo.create(AccountPayload(title: "acct-\(i)", username: "u", password: "p"))
    }
  }

  private func path(_ folder: URL, _ file: String) -> String {
    folder.appending(path: file).path(percentEncoded: false)
  }

  private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

  private func move(_ from: String, to: String) throws {
    for suffix in ["", "-wal", "-shm"] where exists(from + suffix) {
      try FileManager.default.moveItem(atPath: from + suffix, toPath: to + suffix)
    }
  }

  // MARK: - Noticing

  @Test func aFirstRunIsNotAMissingVault() throws {
    let f = try makeFixture()
    defer { f.remove() }
    #expect(!f.model().isVaultMissing)
  }

  @Test func aVaultMovedOutOfAChosenFolderIsMissingNotAFirstRun() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let folder = try f.folder("chosen")
    let file = VaultLocation.databasePath(inChosenFolder: folder)
    try await makeVault(at: file)
    let resolution = VaultLocation.Resolution.custom(.init(folder: folder, databasePath: file))
    #expect(!f.model(resolution).isVaultMissing)  // seen, and remembered

    try move(file, to: path(try f.folder("elsewhere"), "vault.sqlite"))

    #expect(f.model(resolution).isVaultMissing)
  }

  @Test func theLeftoverMarkIsEnoughWithoutARememberedVault() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath)
    try move(f.defaultPath, to: path(try f.folder("elsewhere"), "vault.sqlite"))

    #expect(f.model().isVaultMissing)  // `<db>.hw` is still there
  }

  @Test func unlockingAfterTheFileWentAwayCreatesNothing() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath)
    let model = AppModel(databasePath: f.defaultPath)
    #expect(model.state == .locked())
    try move(f.defaultPath, to: path(try f.folder("elsewhere"), "vault.sqlite"))

    await model.unlock(password: password)

    #expect(model.state == .needsVault)
    #expect(!exists(f.defaultPath))
  }

  @Test func startingOverKeepsALeftoverLog() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath)
    let model = f.model()
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: f.defaultPath + suffix) }
    try Data("unfinished".utf8).write(to: URL(fileURLWithPath: f.defaultPath + "-wal"))
    model.refreshVaultPresence()
    #expect(model.leftoverLogName == "vault.sqlite-wal")

    model.startOver(now: Date(timeIntervalSince1970: 100))

    #expect(!model.isVaultMissing)
    #expect(!exists(f.defaultPath + "-wal"))
    #expect(exists(f.defaultPath + ".orphaned-100-wal"))
  }

  // MARK: - Locating

  @Test func locatingUsesTheVaultWhereItIsAndCarriesItsMark() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 3)
    _ = f.model()  // remembers it
    let seen = try HighWaterMark(sidecarFor: f.defaultPath).read()
    let folder = try f.folder("Keymaker")
    try move(f.defaultPath, to: path(folder, "vault.sqlite"))
    let model = f.model()

    let opening = try #require(try model.opening(folder: folder))
    try model.commit(opening)

    #expect(opening.seen == seen)
    #expect(!exists(path(folder, "PassFort")))  // nothing copied
    guard case .custom(let custom) = VaultLocation.resolveAtLaunch(store: f.store) else {
      Issue.record("expected .custom")
      return
    }
    #expect(custom.databasePath.hasSuffix("/Keymaker/vault.sqlite"))
    let mark = VaultLocation.markURL(named: custom.mark, supportDirectory: f.support)
    let app = AppModel(databasePath: custom.databasePath, highWaterURL: mark)
    await app.unlock(password: password)
    #expect(app.state == .unlocked)
    #expect(app.summaries.count == 3)
  }

  @Test func anotherVaultDoesNotInheritTheOldMark() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    try await makeVault(at: f.defaultPath, writes: 5)
    _ = f.model()
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: f.defaultPath + suffix) }
    let folder = try f.folder("other")
    try await makeVault(at: path(folder, "Work.sqlite"), writes: 1)

    let opening = try #require(try f.model().opening(folder: folder))

    #expect(opening.vault.record?.file == "Work.sqlite")
    #expect(opening.seen == 0)
  }

  @Test func aFolderWithoutOneVaultIsRefused() async throws {
    let f = try makeFixture()
    defer { f.remove() }
    let empty = try f.folder("empty")
    let backups = try f.folder("backups")
    let two = try f.folder("two")
    try await makeVault(at: path(two, "a.sqlite"))
    try await makeVault(at: path(two, "b.sqlite"))
    try await makeVault(at: path(backups, VaultBackup.fileName(vaultID: UUID(), at: .now)))

    for (folder, expected) in [(empty, "no PassFort vault"), (backups, "backups"), (two, "more than one")] {
      let error = #expect(throws: AppError.self) { _ = try f.model().opening(folder: folder) }
      #expect(error?.message.contains(expected) == true)
    }
    #expect(f.store.load() == nil)
  }

  // MARK: - Records

  @Test func anOldRecordStillMeansThePassFortSubfolder() throws {
    let old = Data(#"{"bookmark":"AQID","path":"/Volumes/X"}"#.utf8)
    let record = try JSONDecoder().decode(VaultLocationRecord.self, from: old)
    #expect(record.file == nil)
    #expect(
      VaultLocation.databasePath(inChosenFolder: URL(fileURLWithPath: record.path), file: record.file)
        == "/Volumes/X/PassFort/vault.sqlite")
  }

  @Test func theTrashIsRecognised() {
    #expect(VaultLocation.isInTrash("/Users/me/.Trash/Keymaker/"))
    #expect(VaultLocation.isInTrash("/Volumes/Ext/.Trashes/501/Keymaker/"))
    #expect(!VaultLocation.isInTrash("/Users/me/Trash notes/Keymaker/"))
  }
}
