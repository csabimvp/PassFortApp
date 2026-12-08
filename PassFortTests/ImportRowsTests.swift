import Foundation
import PassFortVault
import Testing

@testable import PassFort

@MainActor
struct ImportRowsTests {
  private func rows(_ filter: SidebarItem, _ query: String) throws -> [Int] {
    let export =
      "Group/Title\tUsername\tPassword\n"
      + "Money.Bank\tme\tpw\nMail\tsomeone@example.com\tpw\nMoney.Broker\tme\tpw\n"
    var accounts = try PasswordSafeImport.plan(Data(export.utf8)).accounts
    accounts[2].payload.category = .bankAccount
    return importRows(from: accounts, in: filter, query: query)
  }

  @Test func searchAndFilterNarrowTheListTogether() throws {
    #expect(try rows(.all, "") == [0, 1, 2])
    #expect(try rows(.all, " EXAMPLE ") == [1])
    #expect(try rows(.tag("Money"), "") == [0, 2])
    #expect(try rows(.tag("Money"), "brok") == [2])
    #expect(try rows(.category(.bankAccount), "") == [2])
    #expect(try rows(.category(.bankAccount), "mail") == [])
  }
}
