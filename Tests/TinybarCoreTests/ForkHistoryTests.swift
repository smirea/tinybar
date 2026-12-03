import Foundation
@testable import TinybarCore
import Testing

@Test func antigravityPricesEachModelFromItsMakersTable() throws {
    let json = #"""
    {"anthropic":{"models":{"claude-sonnet-4-6":{"cost":{"input":3,"output":15}}}},
     "google":{"models":{"gemini-3.1-pro-preview":{"cost":{"input":2,"output":12}},"gemini-4-neon":{"cost":{"input":3,"output":15}}}}}
    """#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    #expect(table.price(provider: .gemini, model: "claude-sonnet-4-6")?.input == 3)
    #expect(table.price(provider: .gemini, model: "gemini-3.1-pro")?.output == 12)
    #expect(table.price(provider: .gemini, model: "gemini-4-neon")?.output == 15)
    #expect(table.price(provider: .gemini, model: "gemini-4-argon-trial") == nil)
}
