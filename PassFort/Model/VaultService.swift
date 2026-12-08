import Foundation
import PassFortCrypto
import PassFortVault

/// The one place the app calls into `PassFortKit`: the device id, the KDF target,
/// and the `PassFortError` → `AppError` translation in a single spot — the app's
/// `VaultCLI`.
///
/// `nonisolated` on purpose: the blocking Argon2id in `calibrate` and the async
/// `Vault.*` calls must run off the main actor, and every method here is pure
/// pass-through to `PassFortKit`.
nonisolated struct VaultService {
  /// This install's device (`m5-sync.md` A.5): `Application Support/PassFort/device.json` in
  /// the container, created on first launch and kept outside the vault file, so a copied or
  /// restored vault never clones it. It stamps every write's HLC and names this Mac to the sync
  /// server. `nil` if the file can't be read or written: local writes then stamp with a fresh id
  /// that isn't kept, which is harmless, and sync refuses to start -- a server would see a new
  /// device on every launch.
  static let storedDevice: DeviceIdentity? = try? DeviceIdentity.loadOrCreate(
    at: DeviceIdentity.defaultURL, name: DeviceIdentity.hostName)

  static let deviceID: UUID = storedDevice?.id ?? UUID()

  /// Sandboxed, so this resolves inside the app's container
  /// (`~/Library/Containers/…/Application Support/PassFort/vault.sqlite`), not the
  /// path the CLI uses. They converge in M5 (sync).
  let databasePath: String

  /// The device every write here is stamped with -- the one sync names to the server, which
  /// `SyncEngine` requires to be the same.
  let deviceID: UUID

  /// Where the anti-rollback mark lives. `nil` is the default, the `<db>.hw` sidecar beside the
  /// vault; a vault in a user-chosen folder keeps its mark in the app's own storage instead
  /// (`VaultLocation.customHighWaterURL`).
  let highWaterURL: URL?

  init(databasePath: String, highWaterURL: URL? = nil, deviceID: UUID = Self.deviceID) {
    self.databasePath = databasePath
    self.highWaterURL = highWaterURL
    self.deviceID = deviceID
  }

  /// The same service for the vault somewhere else.
  func moved(to databasePath: String, highWaterURL: URL?) -> VaultService {
    VaultService(databasePath: databasePath, highWaterURL: highWaterURL, deviceID: deviceID)
  }

  private var highWater: HighWaterMark? { highWaterURL.map(HighWaterMark.init(url:)) }

  /// The mark this vault actually uses: the explicit one, or the sidecar beside the vault.
  private var highWaterMark: HighWaterMark { highWater ?? HighWaterMark(sidecarFor: databasePath) }

  /// Cheap, side-effect-free (§2.3): is there an initialised vault at the path?
  func exists() -> Bool { Vault.exists(databasePath: databasePath) }

  /// Is anything at the path at all? A file that is there but unreadable is `unlock`'s to report.
  func hasFile() -> Bool { FileManager.default.fileExists(atPath: databasePath) }

  /// Which file is at the path: it changes when the vault is replaced rather than written.
  func fileNumber() -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: databasePath))?[.systemFileNumber] as? Int
  }

  /// Measure Argon2id on this machine. Blocks ~500 ms — call inside
  /// `Task.detached` so the UI keeps animating.
  func calibrate(targetMs: UInt32 = 500) throws -> KdfParameters {
    try VaultSession.calibrate(targetMs: targetMs)
  }

  /// Create a vault; with `recovery`, also mint a recovery key (shown once).
  func createVault(
    password: Data, params: KdfParameters, recovery: Bool
  ) async throws -> (repo: VaultRepository, recoveryKey: RecoveryKey?) {
    do {
      if recovery {
        let (repo, key) = try await Vault.createWithRecovery(
          databasePath: databasePath, password: password, params: params, deviceID: deviceID,
          highWater: highWater)
        return (repo, key)
      }
      let repo = try await Vault.create(
        databasePath: databasePath, password: password, params: params, deviceID: deviceID,
        highWater: highWater)
      return (repo, nil)
    } catch {
      throw Self.map(error)
    }
  }

  /// Open the vault — runs the manifest + anti-rollback checks (§5.5).
  func unlock(password: Data) async throws -> VaultRepository {
    do {
      return try await Vault.unlock(
        databasePath: databasePath, password: password, deviceID: deviceID,
        highWater: highWater)
    } catch {
      throw Self.map(error)
    }
  }

  /// Open with the recovery key and re-wrap to `newPassword` (§5.6). The key is spent: the caller
  /// rotates in a fresh one.
  func recover(key: RecoveryKey, newPassword: Data) async throws -> VaultRepository {
    do {
      return try await Vault.recover(
        databasePath: databasePath, recoveryKey: key, newPassword: newPassword, deviceID: deviceID,
        highWater: highWater)
    } catch PassFortError.authFailed {
      throw AppError.recoveryRefused("That recovery key doesn't open this vault.")
    } catch PassFortError.notFound {
      throw AppError.recoveryRefused("This vault has no recovery key.")
    } catch {
      throw Self.map(error)
    }
  }

  /// Build this path's vault from a synced one (`Vault.join`): the server's header, unlocked with
  /// `password`, and sync configured. The first sync run downloads the records.
  func join(
    api: any SyncAPI, endpoint: URL, vaultID: UUID, password: Data
  ) async throws -> VaultRepository {
    try await Vault.join(
      databasePath: databasePath, password: password, api: api, endpoint: endpoint,
      vaultID: vaultID, deviceID: deviceID, highWater: highWater)
  }

  /// The GUI's `verify --accept-restore`: clear the anti-rollback mark so the next
  /// `unlock` accepts the file and repairs the mark forward -- and, with sync on, reset
  /// the sync cursor so the next sync is a full resync (`m5-sync.md` A.10).
  func acceptRestoredBackup() async throws {
    try await Vault.acceptRestoredBackup(databasePath: databasePath, highWater: highWaterMark)
  }

  /// Unlock another vault read-only and read the accounts it could bring into `target`
  /// (`VaultImport.plan`). The source file is not changed.
  func planImport(
    fromVaultAt path: String, unlockingWith credential: VaultImport.Credential,
    into target: VaultRepository
  ) async throws -> ImportPlan {
    do {
      return try await VaultImport.plan(
        fromVaultAt: path, unlockingWith: credential, into: target)
    } catch PassFortError.notFound {
      throw AppError.importRefused("That vault has no recovery key. Unlock it with its password.")
    } catch {
      throw Self.map(error)
    }
  }

  // MARK: - Error translation

  static func map(_ error: Error) -> AppError {
    switch error {
    case VaultImport.Failure.notAVault:
      return .importRefused("That file isn't a PassFort vault.")
    case VaultImport.Failure.sameVault:
      return .importRefused("That's this vault, or a copy of it. There's nothing to import.")
    case VaultImport.Failure.unsupportedSchema:
      return .importRefused(
        "That vault is from a different version of PassFort, so this one can't read it.")
    case PassFortError.authFailed:
      return .wrongPassword
    case VaultError.notFound:
      return .notAVault
    case VaultError.headerChanged:
      return .notNow(
        "The master password or recovery key was changed outside this window. Lock PassFort, "
          + "unlock it, and try again.")
    case VaultManifest.Failure.macMismatch:
      return .tampered
    case VaultManifest.Failure.rollbackDetected(let fileVersion, let lastSeen):
      return .rolledBack(fileVersion: fileVersion, lastSeen: lastSeen)
    default:
      return .io(String(describing: error))
    }
  }
}
