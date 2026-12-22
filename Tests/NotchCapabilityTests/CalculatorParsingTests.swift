import XCTest
@testable import NotchCapabilities

/// The inputs named in edge-case rows ASK-15 (the model's `calculate` tool),
/// UTL-01 (the Calculator utility) and UTL-09 (the Converter), each pinned to
/// one defined result. All three surfaces share `ArithmeticParser`,
/// `NumberGrouping` and `UnitConverter`, so these cover them together.
final class CalculatorParsingTests: XCTestCase {

    private func value(_ expression: String) throws -> Double {
        var parser = ArithmeticParser(expression)
        return try parser.evaluate()
    }

    private func error(_ expression: String) -> String? {
        var parser = ArithmeticParser(expression)
        do {
            _ = try parser.evaluate()
            return nil
        } catch let error as ArithmeticParser.ParseError {
            return error.message
        } catch {
            return "\(error)"
        }
    }

    private func shown(_ expression: String) throws -> String {
        ArithmeticParser.format(try value(expression))
    }

    // MARK: - ASK-15 / UTL-01: commas

    func testWesternThousandsSeparators() throws {
        XCTAssertEqual(try value("1,234"), 1234)
        XCTAssertEqual(try value("1,234,567"), 1_234_567)
        XCTAssertEqual(try value("3,000.50 + 1"), 3001.5)
        XCTAssertEqual(try value("1,000 * 2,000"), 2_000_000)
    }

    func testIndianGrouping() throws {
        XCTAssertEqual(try value("1,20,000"), 120_000)
        XCTAssertEqual(try value("12,34,56,789"), 123_456_789)
        XCTAssertEqual(try value("1,20,000 / 12"), 10_000)
    }

    func testALoneDecimalCommaIsADecimalPoint() throws {
        XCTAssertEqual(try value("1,5"), 1.5)
        XCTAssertEqual(try value("0,25 * 4"), 1)
        XCTAssertEqual(try value("3,1416"), 3.1416)
    }

    func testAmbiguousCommasAreRefusedNotGuessed() {
        for input in ["1,2,3", "1.234,5", "12,3456,7", "123,45,678", "1,234,5"] {
            XCTAssertNotNil(error(input), "\(input) must not be read as some other number")
        }
        XCTAssertEqual(error("1,2,3")?.contains("ambiguous"), true)
    }

    func testATrailingCommaIsPunctuation() throws {
        XCTAssertEqual(try NumberGrouping.normalize("5, then 6"), "5, then 6")
    }

    // MARK: - UTL-01: currency signs

    func testACurrencySignInFrontIsIgnored() throws {
        XCTAssertEqual(try value("$100"), 100)
        XCTAssertEqual(try value("₹1,20,000"), 120_000)
        XCTAssertEqual(try value("€19.99 * 3"), 59.97, accuracy: 1e-9)
        XCTAssertEqual(try value("£5 + $5"), 10)
    }

    // MARK: - ASK-15 / UTL-01: percent

    func testABarePercentIsAHundredth() throws {
        XCTAssertEqual(try value("5%"), 0.05)
        XCTAssertEqual(try value("18% * 240"), 43.2, accuracy: 1e-9)
        XCTAssertEqual(try value("240 * 18%"), 43.2, accuracy: 1e-9)
        XCTAssertEqual(try value("6×7%"), 0.42, accuracy: 1e-12)
    }

    func testAddingOrTakingOffAPercentUsesTheRunningValue() throws {
        XCTAssertEqual(try value("200 + 10%"), 220, accuracy: 1e-9)
        XCTAssertEqual(try value("200 - 10%"), 180, accuracy: 1e-9)
        XCTAssertEqual(try value("200 − 25%"), 150, accuracy: 1e-9)
        XCTAssertEqual(try value("₹500 + 18%"), 590, accuracy: 1e-9)
        // Only a bare percentage gets the rule; a product with one is a number.
        XCTAssertEqual(try value("200 + 10% * 50"), 205, accuracy: 1e-9)
    }

    // MARK: - ASK-15: precedence, division by zero, huge values

    func testUnaryMinusBindsLooserThanPower() throws {
        XCTAssertEqual(try value("-2^2"), -4)
        XCTAssertEqual(try value("(-2)^2"), 4)
        XCTAssertEqual(try value("2^-1"), 0.5)
        XCTAssertEqual(try value("2^3^2"), 512)
        XCTAssertEqual(try value("−3^2 + 10"), 1)
    }

    func testDivisionByZeroIsAnError() {
        XCTAssertEqual(error("1/0"), "division by zero.")
        XCTAssertEqual(error("5 / (2 - 2)"), "division by zero.")
    }

    func testHugeAndUndefinedResultsAreErrorsNotInfinity() {
        XCTAssertEqual(error("10^400"), "the result is too large to show.")
        XCTAssertEqual(error("9^9^9"), "the result is too large to show.")
        XCTAssertEqual(error("1e999"), "the result is too large to show.")
        XCTAssertEqual(error("ln(-1)"), "the result is undefined.")
    }

    func testLargeButFiniteResultsKeepTheirExponent() throws {
        XCTAssertEqual(try shown("10^20"), "1e+20")
        XCTAssertEqual(try shown("2^40"), "1099511627776")
        XCTAssertEqual(try shown("2^53"), "9.007199255e+15")
    }

    func testDeepNestingIsAnErrorNotACrash() {
        let deep = String(repeating: "(", count: 10_000) + "1" + String(repeating: ")", count: 10_000)
        XCTAssertEqual(error(deep), "the expression is nested too deeply.")
        let minuses = String(repeating: "-", count: 10_000) + "1"
        XCTAssertEqual(error(minuses), "the expression is nested too deeply.")
    }

    // MARK: - UTL-01: float noise

    func testFloatingPointNoiseIsHidden() throws {
        XCTAssertEqual(try shown("0.1 + 0.2"), "0.3")
        XCTAssertEqual(try shown("1/3"), "0.3333333333")
        XCTAssertEqual(try shown("2.50 * 2"), "5")
    }

    // MARK: - UTL-01 / UTL-09: the Converter's value field

    func testConverterValueFieldReadsCommasTheSameWay() {
        XCTAssertEqual(UnitConverter.parse("1,20,000"), 120_000)
        XCTAssertEqual(UnitConverter.parse("1,5"), 1.5)
        XCTAssertEqual(UnitConverter.parse("$1,250.75"), 1250.75)
        XCTAssertNil(UnitConverter.parse("1,2,3"))
        XCTAssertNil(UnitConverter.parse("1.234,5"))
    }

    // MARK: - UTL-09: reference conversions

    private func unit(_ category: ConversionCategory, _ id: String) -> ConversionUnit {
        guard let unit = category.unit(id: id) else {
            XCTFail("\(category) has no unit \(id)")
            return category.units[0]
        }
        return unit
    }

    private func convert(_ value: Double, _ category: ConversionCategory,
                         _ from: String, _ to: String) -> Double {
        UnitConverter.convert(value, from: unit(category, from), to: unit(category, to))
    }

    func testNegativeTemperatures() {
        XCTAssertEqual(convert(-40, .temperature, "c", "f"), -40, accuracy: 1e-9)
        XCTAssertEqual(convert(-10, .temperature, "c", "f"), 14, accuracy: 1e-9)
        XCTAssertEqual(convert(-459.67, .temperature, "f", "k"), 0, accuracy: 1e-9)
        XCTAssertEqual(convert(-273.15, .temperature, "c", "k"), 0, accuracy: 1e-9)
    }

    func testUSAndImperialGallonsDiffer() {
        XCTAssertEqual(convert(1, .volume, "gal", "l"), 3.785411784, accuracy: 1e-12)
        XCTAssertEqual(convert(1, .volume, "impgal", "l"), 4.54609, accuracy: 1e-12)
        XCTAssertEqual(convert(1, .volume, "impgal", "gal"), 1.200949925, accuracy: 1e-9)
    }

    func testDecimalAndBinaryDataUnitsDiffer() {
        XCTAssertEqual(convert(1, .data, "mib", "mb"), 1.048576, accuracy: 1e-12)
        XCTAssertEqual(convert(1, .data, "mb", "mib"), 0.95367431640625, accuracy: 1e-12)
        XCTAssertEqual(convert(1, .data, "gb", "gib"), 0.931322574615, accuracy: 1e-12)
        XCTAssertEqual(convert(8, .data, "bit", "b"), 1, accuracy: 1e-12)
    }

    func testZeroAndVeryLargeValues() {
        XCTAssertEqual(convert(0, .length, "km", "mi"), 0)
        XCTAssertEqual(convert(0, .temperature, "c", "f"), 32, accuracy: 1e-9)
        let huge = convert(1e300, .length, "km", "mm")
        XCTAssertTrue(huge.isFinite)
        XCTAssertEqual(huge, 1e306, accuracy: 1e292)
        XCTAssertEqual(UnitConverter.format(1e20), "1.0000e+20")
        XCTAssertEqual(UnitConverter.format(convert(1e308, .length, "km", "mm")), "—",
                       "an overflow shows a dash, not inf")
    }

    /// Fuel economy is a reciprocal scale (L/100 km = 235.215 / mpg), which the
    /// Converter's `value * factor + offset` units cannot express, so it is not
    /// offered rather than offered wrong. This pins that absence until a
    /// reciprocal unit kind exists.
    func testFuelEconomyIsNotOfferedAsALinearUnit() {
        let ids = ConversionCategory.allCases.flatMap { $0.units.map(\.id) }
        XCTAssertFalse(ids.contains("mpg"))
        XCTAssertFalse(ids.contains("l100km"))
    }
}
