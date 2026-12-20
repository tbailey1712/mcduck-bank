import XCTest
@testable import BankCore

final class MoneyTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let de = Locale(identifier: "de_DE")

    private func cents(_ s: String, _ l: Locale? = nil) -> Result<Cents, AmountParseError> {
        Money.parseAmount(s, locale: l ?? us)
    }

    func testParseValidEnUS() {
        let table: [(String, Int)] = [
            ("20", 2000), ("20.5", 2050), (".5", 50), ("1,000", 100_000), ("$20", 2000),
            (" 20.00 ", 2000), ("1000000", 100_000_000), ("20.", 2000), ("123,456", 12_345_600),
            ("1000000.00", 100_000_000), ("0.01", 1), ("007", 700),
        ]
        for (text, expected) in table {
            XCTAssertEqual(cents(text), .success(Cents(value: expected)), text)
        }
    }

    func testParseErrors() {
        let table: [(String, AmountParseError)] = [
            ("20.505", .tooManyDecimals), ("0", .notPositive), ("-5", .notPositive), ("", .empty),
            ("abc", .notANumber), ("1000000.01", .tooLarge), ("1e3", .notANumber),
            ("1,00", .notANumber), ("1,0000", .notANumber), (",100", .notANumber),
            ("$", .empty), ("   ", .empty), ("2 0", .notANumber), ("1 000", .notANumber),
            ("1.2.3", .notANumber), (".", .notANumber), ("$$5", .notANumber),
            ("1,000.5,0", .notANumber), ("2000000", .tooLarge), ("99999999999999999999", .tooLarge),
            ("0.00", .notPositive), ("-0", .notPositive), ("-", .notANumber), ("-abc", .notANumber),
            ("20.5.", .notANumber), ("١٢", .notANumber),
        ]
        for (text, expected) in table {
            XCTAssertEqual(cents(text), .failure(expected), text)
        }
    }

    func testParseGermanLocale() {
        XCTAssertEqual(cents("20,50", de), .success(Cents(value: 2050)))
        XCTAssertEqual(cents("1.000", de), .success(Cents(value: 100_000)))
        XCTAssertEqual(cents("1.000,25", de), .success(Cents(value: 100_025)))
        XCTAssertEqual(cents("1,5.0", de), .failure(.notANumber))
        XCTAssertEqual(cents("20.50", de), .failure(.notANumber))
        XCTAssertEqual(cents("20,50"), .failure(.notANumber))
    }

    func testMaxAmount() {
        XCTAssertEqual(Money.maxAmount, Cents(value: 100_000_000))
    }

    func testFormat() {
        XCTAssertEqual(Money.format(Cents(value: 123_456)), "$1,234.56")
        XCTAssertEqual(Money.format(Cents(value: -500)), "-$5.00")
        XCTAssertEqual(Money.format(Cents(value: 0)), "$0.00")
        XCTAssertEqual(Money.format(Cents(value: 5)), "$0.05")
        XCTAssertEqual(Money.format(Cents(value: 100_000_000)), "$1,000,000.00")
        XCTAssertEqual(Money.format(Cents(value: -123_456_789)), "-$1,234,567.89")
    }

    func testFormatSigned() {
        XCTAssertEqual(Money.formatSigned(Cents(value: 2500), direction: .credit), "+$25.00")
        XCTAssertEqual(Money.formatSigned(Cents(value: 2000), direction: .debit), "-$20.00")
    }

    func testFormatExtremes() {
        XCTAssertEqual(Money.format(Cents(value: Int.min)), "-$92,233,720,368,547,758.08")
        XCTAssertEqual(Money.format(Cents(value: Int.max)), "$92,233,720,368,547,758.07")
        XCTAssertEqual(Money.formatSigned(Cents(value: Int.min), direction: .debit), "-$92,233,720,368,547,758.08")
        XCTAssertEqual(Money.formatSigned(Cents(value: Int.max), direction: .credit), "+$92,233,720,368,547,758.07")
    }

    func testCentsCodableIsBareInteger() throws {
        XCTAssertEqual(try JSONDecoder().decode(Cents.self, from: Data("5".utf8)), Cents(value: 5))
        XCTAssertThrowsError(try JSONDecoder().decode(Cents.self, from: Data("5.5".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(Cents.self, from: Data("\"5\"".utf8)))
        XCTAssertEqual(String(data: try JSONEncoder().encode(Cents(value: 5)), encoding: .utf8), "5")
    }

    func testFormatPercent() {
        XCTAssertEqual(Money.formatPercent(Decimal(string: "2")!), "2.00%")
        XCTAssertEqual(Money.formatPercent(Decimal(string: "-2.14")!), "-2.14%")
        XCTAssertEqual(Money.formatPercent(Decimal(string: "4.5")!), "4.50%")
    }

    func testCentsOrdering() {
        XCTAssertTrue(Cents(value: -1) < Cents(value: 0))
    }

    func testMoneySourceHoldsNoFloatingPoint() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BankCore/Money.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.isEmpty)
        XCTAssertFalse(source.contains("Double"))
        XCTAssertFalse(source.contains("Float"))
    }
}
