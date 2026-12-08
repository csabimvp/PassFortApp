import Foundation
import PassFortVault

/// Puts an item in the Trash. Tests pass their own: they must not fill the real one.
typealias Trash = (URL) throws -> Void

/// A vault about to become a package (`<Name>.pfvault`): where, and how the app comes to point
/// there. Nothing is written until `commit`.
struct PackagePlan {
  let package: URL
  /// The mark the packaged vault uses (`nil`: the sidecar inside the package).
  let highWaterURL: URL?
  let commit: () -> Void

  var databasePath: String { VaultPackage.databasePath(in: package) }

  /// Remove the bare vault at `databasePath` once its package has been opened: gathered into one
  /// folder, which goes to the Trash. Copies set aside earlier (`.pre-…`) stay: they may be other
  /// vaults.
  ///
  /// - Returns: what to tell the user became of them.
  static func discardBareVault(at databasePath: String, name: String, trash: Trash) -> String {
    let fm = FileManager.default
    let files = VaultPackage.files(ofBareVault: databasePath)
    let folder = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
      .appending(path: "\(name) old vault files \(Int(Date.now.timeIntervalSince1970))")
    do {
      try fm.createDirectory(
        at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      for file in files {
        try fm.moveItem(at: file, to: folder.appending(path: file.lastPathComponent))
      }
    } catch {
      return "Some old files couldn't be moved and are still beside it. PassFort no longer uses them."
    }
    do {
      try trash(folder)
      return "The old files are in the Trash."
    } catch {
      return "The old files are in “\(folder.lastPathComponent)”, which you can delete."
    }
  }
}
