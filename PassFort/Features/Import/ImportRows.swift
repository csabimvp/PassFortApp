import Foundation
import PassFortVault

/// Indices of the accounts on offer that the filter (all, a category or a tag) and the search
/// leave showing. The search is the main list's: title, username, website or tag.
func importRows(from accounts: [ImportedAccount], in filter: SidebarItem, query: String) -> [Int] {
  let rows = accounts.map { summary(of: $0.payload) }
  return rows.indices.filter { index in
    let row = rows[index]
    let inFilter =
      switch filter {
      case .category(let category): row.category == category
      case .tag(let tag): row.tags.contains(tag)
      default: true
      }
    return inFilter && matches(row, query: query)
  }
}

/// An offered account as the list's helpers see one. Holds no secret.
func summary(of payload: AccountPayload) -> AccountSummary {
  AccountSummary(
    id: UUID(), title: payload.title, username: payload.username ?? payload.email,
    host: payload.urls.first?.host(), tags: payload.tags, category: payload.category,
    lastUpdated: payload.createdAt)
}
