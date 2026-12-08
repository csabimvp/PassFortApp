import Foundation

/// How an account on offer compares with one already in the vault that it looks like.
public enum ImportMatch: Sendable, Equatable {
  /// The same title and login details: importing it would add nothing.
  case identical
  /// It looks like one that is here, but something differs.
  case similar
}

extension ImportPlan {
  /// Indices into `accounts` that look like an account already in the vault: the same title or
  /// host, with the same username (or email). Compared case-insensitively.
  public func duplicates(of existing: [AccountSummary]) -> Set<Int> {
    Set(lookalikes(in: existing).keys)
  }

  /// The `duplicates`, each marked by how close it is. Only the accounts they look like are
  /// decrypted.
  public func matches(in repo: VaultRepository) async throws -> [Int: ImportMatch] {
    var found: [Int: ImportMatch] = [:]
    for (index, ids) in lookalikes(in: try await repo.summaries()) {
      let offered = LoginDetails(accounts[index].payload)
      found[index] = .similar
      for id in ids {
        if let account = try await repo.account(id: id), LoginDetails(account.payload) == offered {
          found[index] = .identical
          break
        }
      }
    }
    return found
  }

  private func lookalikes(in existing: [AccountSummary]) -> [Int: [UUID]] {
    func key(_ name: String?, _ user: String?) -> String? {
      guard let name, !name.isEmpty else { return nil }
      return name.lowercased() + "\u{0}" + (user ?? "").lowercased()
    }
    var known: [String: [UUID]] = [:]
    for summary in existing where !summary.isDeleted {
      for name in [summary.title, summary.host] {
        if let k = key(name, summary.username) { known[k, default: []].append(summary.id) }
      }
    }
    var found: [Int: [UUID]] = [:]
    for (index, imported) in accounts.enumerated() {
      let payload = imported.payload
      let user = payload.username ?? payload.email
      let ids = [payload.title, payload.urls.first?.host()]
        .flatMap { key($0, user).flatMap { known[$0] } ?? [] }
      if !ids.isEmpty { found[index] = ids }
    }
    return found
  }
}

/// What someone would lose or gain by importing: not dates, histories, tags or the like.
private struct LoginDetails: Equatable {
  let fields: [String]
  let lists: [[String]]
  let oneTimeCode: TOTPConfig?

  init(_ payload: AccountPayload) {
    fields = [
      payload.title, payload.username, payload.email, payload.password, payload.notes,
      payload.memorableWord, payload.pin,
    ].map { $0 ?? "" }
    lists = [
      payload.urls.map(\.absoluteString), payload.recoveryCodes,
      payload.securityQuestions.flatMap { [$0.question, $0.answer] },
      payload.customFields.flatMap { [$0.label, $0.value] },
    ]
    oneTimeCode = payload.totp.map {
      TOTPConfig(secret: $0.secret, algorithm: $0.algorithm, digits: $0.digits, period: $0.period)
    }
  }
}
