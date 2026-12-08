import Foundation

/// A vault kept as one item: `<Name>.pfvault`, a directory holding `vault.sqlite` and everything
/// that goes with it. **The package's name is the vault's name** -- there is no second copy of it
/// inside to disagree. A bare vault file, as earlier versions made, stays a valid vault.
public enum VaultPackage {
  public static let fileExtension = "pfvault"
  public static let databaseName = "vault.sqlite"

  public static func databasePath(in package: URL) -> String {
    package.appending(path: databaseName).path(percentEncoded: false)
  }

  /// The package holding `databasePath`, or `nil` for a bare vault file.
  public static func package(ofDatabase databasePath: String) -> URL? {
    let url = URL(fileURLWithPath: databasePath)
    let parent = url.deletingLastPathComponent()
    guard url.lastPathComponent == databaseName, parent.pathExtension == fileExtension else {
      return nil
    }
    return parent
  }

  /// The path to show a person: the package, not the database inside it.
  public static func displayPath(_ databasePath: String) -> String {
    package(ofDatabase: databasePath)?.path ?? databasePath
  }

  public static func name(ofDatabase databasePath: String) -> String? {
    package(ofDatabase: databasePath)?.deletingPathExtension().lastPathComponent
  }

  /// A name that can be a file name on macOS, Linux and Windows.
  public static func isValidName(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty && trimmed == name && !name.hasPrefix(".") && name.utf8.count <= 100
      && !name.unicodeScalars.contains {
        "/\\:*?\"<>|".unicodeScalars.contains($0) || CharacterSet.controlCharacters.contains($0)
      }
  }

  /// Create the empty package directory (`0700`) and mark it so Finder shows one item.
  ///
  /// - Throws: if something is already at `package`.
  public static func makeDirectory(at package: URL) throws {
    try FileManager.default.createDirectory(
      at: package, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    markAsPackage(package)
  }

  /// A path for a vault about to be made: no extension gets `.pfvault`, and a `.pfvault` means
  /// the database inside it. Any other extension is a bare file, as typed.
  public static func newDatabasePath(_ path: String) -> String {
    let url = URL(fileURLWithPath: path)
    switch url.pathExtension {
    case "": return databasePath(in: url.appendingPathExtension(fileExtension))
    case fileExtension: return databasePath(in: url)
    default: return path
    }
  }

  /// A package kept aside when its place was taken (New Vault, a move): visible and openable, but
  /// not what opening its folder means.
  public static func isSetAside(_ packageName: String) -> Bool {
    packageName.contains(" (before ")
  }

  /// An empty package beside `package` for keeping aside what is about to be replaced,
  /// `<Name> (before <reason> <time>).pfvault`. `nil` if one can't be made there (the sandbox
  /// granted only the package).
  public static func makeSetAside(of package: URL, reason: String, now: Date = .now) -> URL? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HHmmss"  // no colons: this is a file name
    let name =
      "\(package.deletingPathExtension().lastPathComponent) "
      + "(before \(reason) \(formatter.string(from: now)))"
    let sibling = package.deletingLastPathComponent()
      .appending(path: "\(name).\(fileExtension)", directoryHint: .isDirectory)
    return (try? makeDirectory(at: sibling)) == nil ? nil : sibling
  }

  /// The Finder bundle bit. Cosmetic, so a file system that can't hold it is not an error; Linux
  /// has no such thing and shows a folder.
  public static func markAsPackage(_ directory: URL) {
    #if canImport(Darwin)
      let path = directory.path(percentEncoded: false)
      var info = [UInt8](repeating: 0, count: 32)
      _ = getxattr(path, "com.apple.FinderInfo", &info, info.count, 0, 0)
      info[8] |= 0x20  // kHasBundle
      _ = setxattr(path, "com.apple.FinderInfo", &info, info.count, 0, 0)
    #endif
  }

  /// What a path someone typed, or remembered from before, means: the database inside a package;
  /// for a bare vault since made into a package beside itself, that package's; for a package that
  /// has been renamed, the only one left in its folder. Anything else is returned unchanged.
  public static func resolve(_ path: String) -> String {
    let url = URL(fileURLWithPath: path)
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
    if url.pathExtension == fileExtension, !exists || isDirectory.boolValue {
      return exists ? databasePath(in: url) : renamed(url) ?? databasePath(in: url)
    }
    if let package = package(ofDatabase: path),
      !FileManager.default.fileExists(atPath: package.path), let found = renamed(package)
    {
      return found
    }
    if !VaultDatabase.vaultExists(atPath: path), let successor = successor(of: path) {
      return successor
    }
    return path
  }

  /// The vault a missing `package` was renamed to, if its folder leaves no doubt.
  private static func renamed(_ package: URL) -> String? {
    let folder = package.deletingLastPathComponent()
    let packages = packages(in: folder)
    guard packages.count == 1 else { return nil }
    let found = databasePath(in: folder.appending(path: packages[0]))
    return VaultDatabase.vaultExists(atPath: found) ? found : nil
  }

  /// The vault packages in `folder`, set-aside ones not counted.
  public static func packages(in folder: URL) -> [String] {
    let names =
      (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
      ?? []
    return names.filter {
      ($0 as NSString).pathExtension == fileExtension && !isSetAside($0)
    }
  }

  /// The package a bare vault at `databasePath` was turned into. Deliberately narrow, so a
  /// mistyped path never opens some other vault: `<stem>.pfvault` beside it; for a `vault.sqlite`,
  /// the package named after its folder, or the only package there.
  private static func successor(of databasePath: String) -> String? {
    let url = URL(fileURLWithPath: databasePath)
    let folder = url.deletingLastPathComponent()
    var candidates: [URL] = []
    if url.lastPathComponent == databaseName {
      candidates.append(folder.appending(path: "\(folder.lastPathComponent).\(fileExtension)"))
      let packages = packages(in: folder)
      if packages.count == 1 { candidates.append(folder.appending(path: packages[0])) }
    } else {
      let stem = url.deletingPathExtension().lastPathComponent
      candidates.append(folder.appending(path: "\(stem).\(fileExtension)"))
    }
    return candidates.map { self.databasePath(in: $0) }.first(where: VaultDatabase.vaultExists)
  }

  // MARK: - Converting a bare vault

  /// Where the bare vault at `databasePath` goes: beside it, as `name`, numbered if taken.
  public static func destination(forDatabase databasePath: String, name: String) -> URL {
    let folder = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
    var candidate = folder.appending(path: "\(name).\(fileExtension)", directoryHint: .isDirectory)
    var number = 2
    while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
      candidate = folder.appending(
        path: "\(name) \(number).\(fileExtension)", directoryHint: .isDirectory)
      number += 1
    }
    return candidate
  }

  /// Copy the bare vault at `databasePath` into a new package: a consistent snapshot of the whole
  /// database (sync settings included), and its `.hw` mark if it has one beside it. The original
  /// is not touched; whoever calls this removes it only after unlocking the copy.
  @discardableResult
  public static func copy(databasePath: String, to package: URL) throws -> VaultBackup.Info {
    try makeDirectory(at: package)
    do {
      let inside = self.databasePath(in: package)
      let info = try VaultBackup.create(
        databasePath: databasePath, to: URL(fileURLWithPath: inside))
      if FileManager.default.fileExists(atPath: databasePath + ".hw") {
        try FileManager.default.copyItem(atPath: databasePath + ".hw", toPath: inside + ".hw")
      }
      return info
    } catch {
      try? FileManager.default.removeItem(at: package)
      throw error
    }
  }

  /// The files that make up the bare vault at `databasePath`, those that exist. Set-aside copies
  /// (`.pre-…`) are not among them: they may be other vaults.
  public static func files(ofBareVault databasePath: String) -> [URL] {
    let folder = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
    let paths =
      ["", "-wal", "-shm", ".hw"].map { databasePath + $0 }
      + [folder.appending(path: ".metadata_never_index").path(percentEncoded: false)]
    return paths.filter { FileManager.default.fileExists(atPath: $0) }.map(
      URL.init(fileURLWithPath:))
  }
}
