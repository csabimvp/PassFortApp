import Foundation
import PassFortCrypto
import Testing

@testable import PassFortVault

/// `<Name>.pfvault`: making one, finding one from an older path, and backup names.
struct VaultPackageTests {
  private let params = KdfParameters(
    kdfID: 1, memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(count: 16))
  private let password = Data("correct horse".utf8)

  private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "pf-pkg-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func path(_ url: URL) -> String { url.path(percentEncoded: false) }

  @Test func aCopyOpensAndTheOriginalIsUntouched() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let bare = path(dir.appending(path: "vault.sqlite"))
    let repo = try await Vault.create(
      databasePath: bare, password: password, params: params, deviceID: UUID())
    _ = try await repo.create(AccountPayload(title: "one", username: "u", password: "p"))

    let package = VaultPackage.destination(forDatabase: bare, name: "Home")
    let info = try VaultPackage.copy(databasePath: bare, to: package)

    let inside = VaultPackage.databasePath(in: package)
    #expect(VaultBackup.inspect(URL(fileURLWithPath: inside)) == info)
    #expect(FileManager.default.fileExists(atPath: inside + ".hw"))
    #expect(FileManager.default.fileExists(atPath: bare))
    let copy = try await Vault.unlock(databasePath: inside, password: password, deviceID: UUID())
    #expect(try await copy.summaries().count == 1)
    // A second one doesn't write over the first.
    #expect(
      VaultPackage.destination(forDatabase: bare, name: "Home").lastPathComponent
        == "Home 2.pfvault")
  }

  @Test func anOldPathFindsOnlyItsOwnSuccessor() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    func make(_ relative: String) async throws -> String {
      let at = path(dir.appending(path: relative))
      _ = try await Vault.create(
        databasePath: at, password: password, params: params, deviceID: UUID())
      return at
    }
    let work = try await make("Work.pfvault/vault.sqlite")
    _ = try await make("Keymaker/Keymaker.pfvault/vault.sqlite")

    #expect(VaultPackage.resolve(path(dir.appending(path: "Work.pfvault"))) == work)
    #expect(VaultPackage.resolve(path(dir.appending(path: "Work.sqlite"))) == work)
    #expect(
      VaultPackage.resolve(path(dir.appending(path: "Keymaker/vault.sqlite")))
        .hasSuffix("Keymaker/Keymaker.pfvault/vault.sqlite"))
    let typo = path(dir.appending(path: "Wrok.sqlite"))
    #expect(VaultPackage.resolve(typo) == typo)
  }

  @Test func aRenamedPackageIsFollowedOnlyWhenItIsTheOnlyOne() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let new = path(dir.appending(path: "New.pfvault/vault.sqlite"))
    _ = try await Vault.create(
      databasePath: new, password: password, params: params, deviceID: UUID())
    let old = path(dir.appending(path: "Old.pfvault"))

    #expect(VaultPackage.resolve(old) == new)
    #expect(VaultPackage.resolve(old + "/vault.sqlite") == new)

    try VaultPackage.makeDirectory(at: dir.appending(path: "Other.pfvault"))
    #expect(VaultPackage.resolve(old) == path(dir.appending(path: "Old.pfvault/vault.sqlite")))
  }

  @Test func namesForNewVaults() {
    #expect(VaultPackage.newDatabasePath("/v/Home") == "/v/Home.pfvault/vault.sqlite")
    #expect(VaultPackage.newDatabasePath("/v/Home.pfvault") == "/v/Home.pfvault/vault.sqlite")
    #expect(VaultPackage.newDatabasePath("/v/home.sqlite") == "/v/home.sqlite")
    #expect(VaultPackage.isValidName("My Vault"))
    for bad in ["", " padded ", ".hidden", "a/b", "a:b", "what?"] {
      #expect(!VaultPackage.isValidName(bad), "\(bad)")
    }
  }

  @Test func backupNamesCarryTheVaultsNameAndOldOnesStillCount() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let id = UUID()
    func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }
    let old = VaultBackup.fileName(vaultID: id, at: at(1_700_000_000))
    let named = VaultBackup.fileName(vaultID: id, at: at(1_800_000_000), name: "My Vault - 2")
    let other = VaultBackup.fileName(vaultID: UUID(), at: at(1_900_000_000), name: "My Vault")
    #expect(old.hasPrefix("passfort-vault-"))
    #expect(named.hasPrefix("passfort-My-Vault-2-\(id.uuidString.lowercased())-"))
    #expect(VaultBackup.date(inFileName: named) == at(1_800_000_000))
    for name in [old, named, other] { try Data().write(to: dir.appending(path: name)) }

    #expect(try VaultBackup.backups(in: dir, vaultID: id).map(\.lastPathComponent) == [named, old])
  }
}
