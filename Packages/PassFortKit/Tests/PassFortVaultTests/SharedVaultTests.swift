import Foundation
import PassFortCrypto
import Testing

@testable import PassFortVault

/// The app and the CLI on one vault file: two repositories, each with its own connection and
/// session, as two programs would have.
struct SharedVaultTests {

  private let params = KdfParameters(
    kdfID: 1, memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(count: 16))
  private let password = Data("correct horse".utf8)
  private let newPassword = Data("battery staple".utf8)

  private struct Shared {
    let folder: URL
    let path: String
    let app: VaultRepository
    let cli: VaultRepository
    func remove() { try? FileManager.default.removeItem(at: folder) }
  }

  private func makeShared() async throws -> Shared {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "pf-shared-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let path = folder.appending(path: "vault.sqlite").path(percentEncoded: false)
    _ = try await Vault.create(
      databasePath: path, password: password, params: params, deviceID: UUID())
    // The app keeps its mark in its own storage; the CLI uses the sidecar.
    let app = try await Vault.unlock(
      databasePath: path, password: password, deviceID: UUID(),
      highWater: HighWaterMark(url: folder.appending(path: "app.hw")))
    let cli = try await Vault.unlock(databasePath: path, password: password, deviceID: UUID())
    return Shared(folder: folder, path: path, app: app, cli: cli)
  }

  private func opens(_ path: String, with password: Data) async -> Bool {
    (try? await Vault.unlock(databasePath: path, password: password, deviceID: UUID())) != nil
  }

  @Test func eachSeesAndExtendsTheOthersWrites() async throws {
    let v = try await makeShared()
    defer { v.remove() }

    let fromApp = try await v.app.create(AccountPayload(title: "a", username: "u", password: "p"))
    let fromCLI = try await v.cli.create(AccountPayload(title: "b", username: "u", password: "p"))
    _ = try await v.app.update(id: fromCLI.id) { $0.username = "edited by the app" }
    _ = try await v.cli.update(id: fromApp.id) { $0.username = "edited by the cli" }

    #expect(try await v.app.summaries().count == 2)
    #expect(try await v.cli.summaries().count == 2)
    #expect(await opens(v.path, with: password))  // the manifest still verifies
  }

  @Test func aPasswordChangeElsewhereIsNotUndoneByANewRecoveryKey() async throws {
    let v = try await makeShared()
    defer { v.remove() }
    _ = try await v.cli.changePassword(
      current: password, new: newPassword, issueRecoveryKey: false)

    await #expect(throws: VaultError.headerChanged) { _ = try await v.app.rotateRecoveryKey() }

    #expect(await opens(v.path, with: newPassword))
    #expect(!(await opens(v.path, with: password)))
    // The records are sealed under the same key, so the open app can still write.
    _ = try await v.app.create(AccountPayload(title: "after", username: "u", password: "p"))
  }

  @Test func rotatingTwiceAndAfterAPasswordChangeStillWorks() async throws {
    let v = try await makeShared()
    defer { v.remove() }

    _ = try await v.app.rotateRecoveryKey()
    _ = try await v.app.rotateRecoveryKey()
    _ = try await v.app.changePassword(
      current: password, new: newPassword, issueRecoveryKey: true)
    _ = try await v.app.rotateRecoveryKey()

    #expect(await opens(v.path, with: newPassword))
  }
}
