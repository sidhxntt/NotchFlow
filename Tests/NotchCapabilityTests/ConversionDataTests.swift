import XCTest
@testable import NotchCapabilities

/// CSV, JSON, YAML and Excel, into each other and back.
final class ConversionDataTests: ConversionTestCase {
    private static let sample = """
    name,qty,price,active,code,note,id
    "Café, Ltd",3,1.50,true,007,"line1
    line2",12345678901234567890
    O'Brien,-4,1e3,false,A1,"say ""hi"" now",42
    Empty,,,,,,
    """ + "\n"

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func testATableSurvivesEveryFormatUnchanged() throws {
        let csv = try write(Self.sample, to: "table.csv")
        for target in ["json", "yaml", "xlsx"] {
            let converted = try convert(csv, to: target)
            let back = try convert(converted, to: "csv")
            XCTAssertEqual(try text(back), Self.sample, "through \(target)")
        }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("converted/table.json"))) as? [[String: Any]]
        XCTAssertEqual(json?.count, 3)
        XCTAssertEqual(json?[0]["name"] as? String, "Café, Ltd")
        XCTAssertEqual(json?[0]["qty"] as? Int, 3)
        XCTAssertEqual(json?[0]["active"] as? Bool, true)
        XCTAssertEqual(json?[0]["code"] as? String, "007", "a code is not a number")
        XCTAssertEqual(json?[0]["id"] as? String, "12345678901234567890", "an ID keeps every digit")
        XCTAssertTrue(json?[2]["qty"] is NSNull)
    }

    func testAnExcelFileIsOneExcelCouldHaveMade() throws {
        let xlsx = try convert(try write(Self.sample, to: "table.csv"), to: "xlsx")
        try run("/usr/bin/unzip", ["-tq", xlsx.path])
        let archive = try ZipReader(xlsx, job: ConversionJob())
        for name in archive.entries.keys { XCTAssertNoThrow(try XMLDocument(data: try XCTUnwrap(try archive.data(name))), name) }
        let sheet = String(decoding: try XCTUnwrap(try archive.data("xl/worksheets/sheet1.xml")), as: UTF8.self)
        XCTAssertTrue(sheet.contains("<c r=\"B2\"><v>3</v></c>"), "a number is stored as one")
        XCTAssertTrue(sheet.contains("<c r=\"D2\" t=\"b\"><v>1</v></c>"))
        XCTAssertTrue(sheet.contains("<c r=\"A1\" s=\"1\""), "the header is bold")
    }

    func testAWorkbookWithSharedStringsDatesAndMoreSheetsIsRead() throws {
        let url = root.appendingPathComponent("book.xlsx")
        let writer = try ZipWriter(url)
        let main = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        try writer.add("xl/workbook.xml", Data("""
        <workbook \(main) xmlns:r="r"><sheets><sheet name="Sales" sheetId="4" r:id="rId9"/><sheet name="Other" sheetId="5" r:id="rId2"/></sheets></workbook>
        """.utf8))
        try writer.add("xl/_rels/workbook.xml.rels", Data("<Relationships><Relationship Id=\"rId9\" Target=\"worksheets/data.xml\"/></Relationships>".utf8))
        try writer.add("xl/sharedStrings.xml", Data("""
        <sst \(main)><si><t>Day</t></si><si><r><t>To</t></r><r><t>tal</t></r><rPh><t>no</t></rPh></si><si><t>Label</t></si></sst>
        """.utf8))
        try writer.add("xl/styles.xml", Data("""
        <styleSheet \(main)><numFmts><numFmt numFmtId="170" formatCode="dd/mm/yyyy hh:mm"/><numFmt numFmtId="171" formatCode="[Red]0.00&quot;d&quot;"/></numFmts>
        <cellXfs><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="170"/><xf numFmtId="171"/></cellXfs></styleSheet>
        """.utf8))
        try writer.add("xl/worksheets/data.xml", Data("""
        <worksheet \(main)><sheetData>
        <row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="D1" t="s"><v>2</v></c></row>
        <row r="3"><c r="A3" s="1"><v>45292</v></c><c r="B3" s="3"><v>0.30000000000000004</v></c><c r="D3" t="inlineStr"><is><t>x</t></is></c></row>
        <row r="4"><c r="A4" s="2"><v>45292.75</v></c><c r="B4"><f>1+1</f><v>2</v></c><c r="D4" t="str"><v>sum</v></c></row>
        </sheetData></worksheet>
        """.utf8))
        try writer.finish()

        let outcome = FileConversionService.execute(action: try action("csv", for: url), input: url)
        XCTAssertEqual(outcome.kind, .success, outcome.message)
        XCTAssertEqual(outcome.message, "book.csv (first of 2 sheets)")
        XCTAssertEqual(try text(outcome.outputs[0]), "Day,Total,Label\n2024-01-01,0.3,x\n2024-01-01T18:00:00,2,sum\n")
    }

    func testExcelDatesMatchTheCalendar() {
        XCTAssertEqual(SpreadsheetReader.date(1, is1904: false), "1900-01-01")
        XCTAssertEqual(SpreadsheetReader.date(61, is1904: false), "1900-03-01")
        XCTAssertEqual(SpreadsheetReader.date(45_351, is1904: false), "2024-02-29")
        XCTAssertEqual(SpreadsheetReader.date(0.5, is1904: false), "12:00:00")
        XCTAssertEqual(SpreadsheetReader.date(0, is1904: true), "1904-01-01")
        XCTAssertTrue(SpreadsheetReader.isDateFormat("yyyy-mm-dd"))
        XCTAssertFalse(SpreadsheetReader.isDateFormat("#,##0.00 \"days\""))
        XCTAssertFalse(SpreadsheetReader.isDateFormat("[Red]0.00"))
    }

    func testJSONAndYAMLKeepTheirWholeShapeOrderAndNumbers() throws {
        let json = """
        {
          "zeta": 1,
          "alpha": {
            "nested": [
              1,
              2.50,
              null,
              []
            ]
          },
          "big": 12345678901234567890,
          "text": "é 😀 \\"q\\" #1: x",
          "lines": "a\\nb\\n",
          "looks": [
            "no",
            "007",
            "1.5",
            "2024-01-02",
            "12:30",
            "",
            " x",
            "- y",
            "null",
            "a\\n\\nb"
          ]
        }

        """
        let source = try write(json, to: "config.json")
        let yaml = try convert(source, to: "yaml")
        let written = try text(yaml)
        XCTAssertTrue(written.hasPrefix("zeta: 1\nalpha:\n  nested:\n    - 1\n"), written)
        XCTAssertEqual(try text(try convert(yaml, to: "json")), json)
    }

    func testYAMLAnchorsBlocksAndCommentsAreUnderstood() throws {
        let yaml = try write("""
        # settings
        defaults: &d {timeout: 30, retry: true}
        web:
          <<: *d
          retry: false
          ports: ["80:80", 0x1F]
          note: |
            one
            two
        """, to: "compose.yaml")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: try convert(yaml, to: "json"))) as? [String: [String: Any]]
        XCTAssertEqual(json?["web"]?["timeout"] as? Int, 30)
        XCTAssertEqual(json?["web"]?["retry"] as? Bool, false)
        XCTAssertEqual(json?["web"]?["note"] as? String, "one\ntwo")
        XCTAssertEqual((json?["web"]?["ports"] as? [Any])?.last as? Int, 31)
    }

    func testCSVFromOtherCountriesAndPrograms() throws {
        let semicolons = try write("a;b\r\n1;2,5\r\n", to: "euro.csv")
        XCTAssertEqual(try text(try convert(semicolons, to: "json")), "[\n  {\n    \"a\": 1,\n    \"b\": \"2,5\"\n  }\n]\n")
        let latin = try write(Data([0x6E, 0x0A, 0x63, 0x61, 0x66, 0xE9, 0x0A]), to: "latin.csv")
        XCTAssertTrue(try text(try convert(latin, to: "json")).contains("café"))
        let quoted = try write("\"n\",\"n\",\"\"\n\"1\",\"2\",\"3\"\n", to: "quoted.csv")
        XCTAssertEqual(try text(try convert(quoted, to: "json")), "[\n  {\n    \"n\": 1,\n    \"n_1\": 2,\n    \"column3\": 3\n  }\n]\n")
        let tabs = try write("a\tb\n1\tx,y\n", to: "tabs.tsv")
        XCTAssertEqual(try text(try convert(tabs, to: "csv")), "a,b\n1,\"x,y\"\n")
    }

    func testRecordsWithDifferentKeysLineUpInOneTable() throws {
        let source = try write(#"{"page": 1, "items": [{"b": 1, "a": 2}, {"a": 3, "c": [1, {"d": null}]}]}"#, to: "api.json")
        XCTAssertEqual(try text(try convert(source, to: "csv")), "b,a,c\n1,2,\n,3,\"[1,{\"\"d\"\":null}]\"\n")
    }

    func testBadDataFailsWithTheLineAndNeverHangs() throws {
        let laughs = "a: &a [x,x,x,x,x,x,x,x,x]\n" + zip("bcdefghij", "abcdefghi").map { "\($0): &\($0) [" + [String](repeating: "*\($1)", count: 9).joined(separator: ",") + "]\n" }.joined()
        let cases: [(String, String, String)] = [
            ("bad.json", "{\"a\": 1,\n\"b\": }", "This isn't valid JSON (line 2)"),
            ("deep.json", String(repeating: "[", count: 100_000), "The data is nested too deeply to convert"),
            ("bad.yaml", "a: b\n c: [\n", "This isn't valid YAML (line 2)"),
            ("deep.yaml", String(repeating: "[", count: 5000), "The data is nested too deeply to convert"),
            ("laughs.yaml", laughs, "The file is too large to convert"),
            ("empty.json", "", "The file is empty"),
            ("header.csv", "a,b\n", "There is no data in this file"),
            ("fake.xlsx", "PK not really a workbook, just some text", "The file is damaged or isn't a real Office file"),
            ("word.json", "\"just text\"", "This file doesn't hold a table of data"),
        ]
        for (name, content, reason) in cases {
            let url = try write(content, to: name)
            let target = name.hasSuffix("json") ? "csv" : "json"
            let outcome = FileConversionService.execute(action: try action(target, for: url), input: url)
            XCTAssertEqual(outcome.kind, .failure, name)
            XCTAssertEqual(outcome.message, reason, name)
        }
        XCTAssertFalse(names(in: "").contains("converted"))
    }
}
