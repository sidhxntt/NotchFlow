import Foundation

/// CSV, JSON, YAML and Excel into each other.
enum DataConverter {
    /// Returns a note for the row when the result leaves something out.
    static func convert(_ input: URL, from source: String, to target: String, output: URL, job: ConversionJob) throws -> String? {
        var note: String?
        let value: DataValue
        switch source {
        case "csv": value = .array(try CSV.read(try TextFile.read(input), job: job))
        case "tsv": value = .array(try CSV.read(try TextFile.read(input), separator: "\t", job: job))
        case "json": value = try JSONReader.read(try TextFile.read(input), job: job)
        case "yaml", "yml": value = try YAMLReader.read(try TextFile.read(input), job: job)
        case "xlsx":
            let sheet = try SpreadsheetReader.read(input, job: job)
            value = .array(sheet.rows)
            if sheet.sheetCount > 1 { note = "first of \(sheet.sheetCount) sheets" }
        default: throw ConversionError.failed("Can't read a \(source) file")
        }
        if case .array([]) = value { throw ConversionError.failed("There is no data in this file") }
        try job.checkpoint()

        switch target {
        // JSON and YAML hold the same shapes, so nothing has to be flattened
        // on the way between them.
        case "json": try write(try JSONWriter.text(value, job: job), to: output)
        case "yaml": try write(try YAMLWriter.text(value, job: job), to: output)
        case "csv": try write(try CSV.text(try table(value), job: job), to: output)
        case "xlsx": try SpreadsheetWriter.write(try table(value), to: output, job: job)
        default: throw ConversionError.failed("Can't convert data to \(target)")
        }
        return note
    }

    private static func write(_ text: String, to output: URL) throws {
        let file = try FileHandle(creating: output)
        try file.write(contentsOf: Data(text.utf8))
        try file.close()
    }

    struct Table {
        var columns: [String]
        var rows: [[DataValue]]
    }

    /// Lays a value out as rows and columns. A list of records is one row
    /// each; a wrapper like `{"items": […]}` is its list; anything else is a
    /// single row.
    static func table(_ value: DataValue) throws -> Table {
        let items: [DataValue]
        switch value {
        case let .array(list): items = list
        case let .object(object):
            let lists = object.keys.compactMap { key -> [DataValue]? in
                guard case let .array(list)? = object[key], case .object? = list.first else { return nil }
                return list
            }
            items = lists.first ?? [value]
        default: throw ConversionError.failed("This file doesn't hold a table of data")
        }
        guard !items.isEmpty else { throw ConversionError.failed("There is no data in this file") }

        var columns: [String] = []
        var known: [String: Int] = [:]
        func column(_ name: String) {
            if known[name] == nil { known[name] = columns.count; columns.append(name) }
        }
        for item in items {
            switch item {
            case let .object(object): object.keys.forEach(column)
            case let .array(cells): cells.indices.forEach { column("column\($0 + 1)") }
            default: column("value")
            }
        }
        guard !columns.isEmpty else { throw ConversionError.failed("There is no data in this file") }
        let rows = items.map { item -> [DataValue] in
            var row = [DataValue](repeating: .null, count: columns.count)
            switch item {
            case let .object(object): for key in object.keys { if let index = known[key] { row[index] = object[key] ?? .null } }
            case let .array(cells): for (index, cell) in cells.enumerated() { if let place = known["column\(index + 1)"] { row[place] = cell } }
            default: if let place = known["value"] { row[place] = item }
            }
            return row
        }
        return Table(columns: columns, rows: rows)
    }

    /// Column names made usable as keys: none empty, none twice.
    static func uniqueNames(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.enumerated().map { index, name in
            let base = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "column\(index + 1)" : name
            var candidate = base
            var suffix = 1
            while !used.insert(candidate).inserted { candidate = "\(base)_\(suffix)"; suffix += 1 }
            return candidate
        }
    }
}

// MARK: - CSV

enum CSV {
    static func read(_ text: String, separator: Character? = nil, job: ConversionJob) throws -> [DataValue] {
        let bytes = Array(text.utf8)
        let separator = separator?.asciiValue ?? guessSeparator(bytes)
        var rows = try split(bytes, separator: separator, job: job)
        rows.removeAll { $0.allSatisfy { $0.text.isEmpty } }
        guard let header = rows.first else { throw ConversionError.failed("There is no data in this file") }
        let width = rows.reduce(0) { max($0, $1.count) }
        let names = DataConverter.uniqueNames((0..<width).map { $0 < header.count ? header[$0].text : "" })
        // Quotes around a number say it is text, unless the program that wrote
        // the file puts them around everything.
        let quotesEverything = rows.dropFirst().allSatisfy { $0.allSatisfy { $0.wasQuoted || $0.text.isEmpty } }
        return rows.dropFirst().map { row in
            var object = DataObject()
            for (index, name) in names.enumerated() where index < max(row.count, header.count) {
                object[name] = index < row.count ? typed(row[index], ignoringQuotes: quotesEverything) : .null
            }
            return .object(object)
        }
    }

    private struct Field {
        var text: String
        var wasQuoted: Bool
    }

    /// Numbers and true/false become themselves, unless they were quoted or
    /// would change by it: `007` and a 20-digit ID stay text.
    private static func typed(_ field: Field, ignoringQuotes: Bool) -> DataValue {
        let isText = field.wasQuoted && !ignoringQuotes
        if field.text.isEmpty { return isText ? .string("") : .null }
        if isText { return .string(field.text) }
        if DataNumber.isExact(field.text) { return .number(field.text) }
        switch field.text {
        case "true", "TRUE", "True": return .bool(true)
        case "false", "FALSE", "False": return .bool(false)
        default: return .string(field.text)
        }
    }

    /// Excel writes semicolons in half of Europe, and exports often use tabs.
    /// The separator is the one the first line has most of, outside quotes.
    private static func guessSeparator(_ bytes: [UInt8]) -> UInt8 {
        var counts: [UInt8: Int] = [:]
        var isQuoted = false
        for byte in bytes.prefix(64 * 1024) {
            if byte == UInt8(ascii: "\"") { isQuoted.toggle(); continue }
            if isQuoted { continue }
            if byte == 10 { break }
            if [UInt8(ascii: ","), UInt8(ascii: ";"), 9, UInt8(ascii: "|")].contains(byte) { counts[byte, default: 0] += 1 }
        }
        let comma = UInt8(ascii: ",")
        return counts.max { ($0.value, $0.key == comma ? 1 : 0) < ($1.value, $1.key == comma ? 1 : 0) }?.key ?? comma
    }

    private static func split(_ bytes: [UInt8], separator: UInt8, job: ConversionJob) throws -> [[Field]] {
        let quote = UInt8(ascii: "\"")
        var rows: [[Field]] = []
        var row: [Field] = []
        var field: [UInt8] = []
        var isQuoted = false, wasQuoted = false
        var index = 0
        func endField() {
            row.append(Field(text: String(decoding: field, as: UTF8.self), wasQuoted: wasQuoted))
            field.removeAll(keepingCapacity: true)
            wasQuoted = false
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if isQuoted {
                if byte != quote { field.append(byte); continue }
                if index < bytes.count, bytes[index] == quote { field.append(quote); index += 1 } else { isQuoted = false }
            } else if byte == quote, field.isEmpty, !wasQuoted {
                isQuoted = true
                wasQuoted = true
            } else if byte == separator {
                endField()
            } else if byte == 10 {
                endField()
                rows.append(row)
                row = []
                if rows.count % 1024 == 0 { try job.checkpoint() }
            } else {
                field.append(byte)
            }
        }
        if !field.isEmpty || !row.isEmpty || wasQuoted { endField(); rows.append(row) }
        return rows
    }

    static func text(_ table: DataConverter.Table, job: ConversionJob) throws -> String {
        var output = table.columns.map { quoted($0) }.joined(separator: ",") + "\n"
        for (index, row) in table.rows.enumerated() {
            if index % 1024 == 0 { try job.checkpoint(); job.report(Double(index) / Double(table.rows.count)) }
            output += try row.map { value -> String in
                switch value {
                case .null: return ""
                case let .bool(flag): return flag ? "true" : "false"
                case let .number(text): return text
                case let .string(text):
                    // Quoted if it would otherwise be read back as a number.
                    let isAmbiguous = DataNumber.isExact(text) || ["true", "false"].contains(text.lowercased())
                    return isAmbiguous ? "\"\(text)\"" : quoted(text)
                case .array, .object: return quoted(try JSONWriter.compact(value, job: job))
                }
            }.joined(separator: ",") + "\n"
        }
        return output
    }

    private static func quoted(_ text: String) -> String {
        let needsQuotes = text.isEmpty || text.first == " " || text.last == " "
            || text.unicodeScalars.contains { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }
        return needsQuotes ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}

// MARK: - Excel

enum SpreadsheetWriter {
    private static let maximumRows = 1_048_576, maximumColumns = 16_384, longestText = 32_767
    private static let schemas = "http://schemas.openxmlformats.org"
    private static let header = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    static func write(_ table: DataConverter.Table, to output: URL, job: ConversionJob) throws {
        guard table.rows.count < maximumRows, table.columns.count <= maximumColumns else {
            throw ConversionError.failed("There are more rows or columns than Excel allows")
        }
        let names = table.columns.indices.map(columnName)
        var sheet = Data((header + "<worksheet xmlns=\"\(schemas)/spreadsheetml/2006/main\"><sheetData>").utf8)
        sheet += Data("<row r=\"1\">".utf8)
        for (index, column) in table.columns.enumerated() {
            sheet += Data(try textCell(column, at: names[index] + "1", style: " s=\"1\"").utf8)
        }
        sheet += Data("</row>".utf8)
        for (index, row) in table.rows.enumerated() {
            if index % 512 == 0 { try job.checkpoint(); job.report(Double(index) / Double(table.rows.count)) }
            var line = "<row r=\"\(index + 2)\">"
            for (column, value) in row.enumerated() {
                let place = "\(names[column])\(index + 2)"
                switch value {
                case .null: break
                case let .bool(flag): line += "<c r=\"\(place)\" t=\"b\"><v>\(flag ? 1 : 0)</v></c>"
                case let .number(text):
                    line += DataNumber.isExact(text) ? "<c r=\"\(place)\"><v>\(text)</v></c>" : try textCell(text, at: place)
                case let .string(text): line += try textCell(text, at: place)
                case .array, .object: line += try textCell(try JSONWriter.compact(value, job: job), at: place)
                }
            }
            sheet += Data((line + "</row>").utf8)
        }
        sheet += Data("</sheetData></worksheet>".utf8)

        let archive = try ZipWriter(output)
        try archive.add("[Content_Types].xml", Data(contentTypes.utf8))
        try archive.add("_rels/.rels", Data(relationships([("officeDocument", "xl/workbook.xml")]).utf8))
        try archive.add("xl/workbook.xml", Data(workbook.utf8))
        try archive.add("xl/_rels/workbook.xml.rels", Data(relationships([("worksheet", "worksheets/sheet1.xml"), ("styles", "styles.xml")]).utf8))
        try archive.add("xl/styles.xml", Data(styles.utf8))
        try job.checkpoint()
        try archive.add("xl/worksheets/sheet1.xml", sheet)
        try archive.finish()
    }

    /// The text goes in the cell itself rather than a shared table, which
    /// every spreadsheet reads and lets the sheet be written in one pass.
    private static func textCell(_ text: String, at place: String, style: String = "") throws -> String {
        guard text.utf16.count <= longestText else { throw ConversionError.failed("A cell holds more text than Excel allows") }
        return "<c r=\"\(place)\"\(style) t=\"inlineStr\"><is><t xml:space=\"preserve\">\(text.xmlEscaped)</t></is></c>"
    }

    static func columnName(_ index: Int) -> String {
        var number = index + 1
        var name = ""
        while number > 0 {
            name = String(UnicodeScalar(UInt8(65 + (number - 1) % 26))) + name
            number = (number - 1) / 26
        }
        return name
    }

    private static let contentTypes = header + """
    <Types xmlns="\(schemas)/package/2006/content-types"><Default Extension="rels" \
    ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>\
    <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
    <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
    <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>
    """

    private static func relationships(_ items: [(type: String, target: String)]) -> String {
        let rows = items.enumerated().map { index, item in
            "<Relationship Id=\"rId\(index + 1)\" Type=\"\(schemas)/officeDocument/2006/relationships/\(item.type)\" Target=\"\(item.target)\"/>"
        }
        return header + "<Relationships xmlns=\"\(schemas)/package/2006/relationships\">" + rows.joined() + "</Relationships>"
    }

    private static let workbook = header + """
    <workbook xmlns="\(schemas)/spreadsheetml/2006/main" xmlns:r="\(schemas)/officeDocument/2006/relationships">\
    <sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>
    """

    /// Two cell styles: plain, and bold for the header row.
    private static let styles = header + """
    <styleSheet xmlns="\(schemas)/spreadsheetml/2006/main">\
    <fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>\
    <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>\
    <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
    <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
    <cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\
    <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs>\
    <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
    """
}

enum SpreadsheetReader {
    /// The first sheet's rows, keyed by its first row.
    static func read(_ url: URL, job: ConversionJob) throws -> (rows: [DataValue], sheetCount: Int) {
        let archive = try ZipReader(url, job: job)
        guard let data = try archive.data("xl/workbook.xml") else {
            throw ConversionError.failed("The file is damaged or isn't a real Excel workbook")
        }
        let workbook = try XMLElementNode.parse(data, job: job)
        let sheets = workbook.first("sheets")?.children.filter { $0.name == "sheet" } ?? []
        var path = "xl/worksheets/sheet1.xml"
        if let id = sheets.first?.attributes["r:id"], let links = try archive.data("xl/_rels/workbook.xml.rels") {
            let link = try XMLElementNode.parse(links, job: job).children.first { $0.attributes["Id"] == id }
            if let target = link?.attributes["Target"] { path = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target }
        }
        guard let sheet = try archive.data(path) else { throw ConversionError.failed("There is no worksheet in this workbook") }

        let strings = SharedStrings(job: job)
        if let shared = try archive.data("xl/sharedStrings.xml") { try XMLEvents.run(shared, delegate: strings) }
        let dateStyles = try dateStyles(archive, job: job)
        let is1904 = ["1", "true"].contains(workbook.first("workbookPr")?.attributes["date1904"] ?? "")
        let reader = SheetEvents(strings: strings.values, dateStyles: dateStyles, is1904: is1904, job: job)
        try XMLEvents.run(sheet, delegate: reader)
        return (rows(reader.rows), max(sheets.count, 1))
    }

    private static func rows(_ cells: [[Int: DataValue]]) -> [DataValue] {
        guard let header = cells.first else { return [] }
        // Only columns something is in, so one stray cell far to the right
        // costs one column and not sixteen thousand.
        let columns = Set(cells.flatMap(\.keys)).sorted()
        let names = columns.map { column -> String in
            switch header[column] {
            case let .string(text)?, let .number(text)?: return text
            case let .bool(flag)?: return flag ? "TRUE" : "FALSE"
            default: return "column\(column + 1)"
            }
        }
        let unique = DataConverter.uniqueNames(names)
        return cells.dropFirst().map { row in
            var object = DataObject()
            for (column, name) in zip(columns, unique) { object[name] = row[column] ?? .null }
            return .object(object)
        }
    }

    // MARK: Which cells are dates

    /// Excel stores a date as a number and says only in its style that it is
    /// one.
    private static func dateStyles(_ archive: ZipReader, job: ConversionJob) throws -> Set<Int> {
        guard let data = try archive.data("xl/styles.xml") else { return [] }
        let root = try XMLElementNode.parse(data, job: job)
        var custom: [Int: Bool] = [:]
        for format in root.first("numFmts")?.children ?? [] {
            guard let id = format.attributes["numFmtId"].flatMap({ Int($0) }) else { continue }
            custom[id] = isDateFormat(format.attributes["formatCode"] ?? "")
        }
        var result = Set<Int>()
        for (index, style) in (root.first("cellXfs")?.children ?? []).enumerated() {
            guard let id = style.attributes["numFmtId"].flatMap({ Int($0) }) else { continue }
            let isBuiltIn = (14...22).contains(id) || (27...36).contains(id) || (45...47).contains(id) || (50...58).contains(id)
            if custom[id] ?? isBuiltIn { result.insert(index) }
        }
        return result
    }

    static func isDateFormat(_ code: String) -> Bool {
        var isQuoted = false, isBracketed = false, isEscaped = false
        for character in code.lowercased() {
            if isEscaped { isEscaped = false; continue }
            switch character {
            case "\\", "_", "*": isEscaped = true
            case "\"": isQuoted.toggle()
            case "[": isBracketed = true
            case "]": isBracketed = false
            case ";" where !isQuoted: return false
            case "d", "m", "y", "h", "s": if !isQuoted, !isBracketed { return true }
            default: break
            }
        }
        return false
    }

    /// Days since the end of 1899 as an ISO date, time, or both.
    static func date(_ serial: Double, is1904: Bool) -> String? {
        guard serial >= 0, serial < 2_958_466 else { return nil }
        let days = serial.rounded(.down)
        var seconds = Int(((serial - days) * 86_400).rounded())
        var offset = Int(days) - (is1904 ? 24_107 : 25_569)
        // Excel believes 1900 was a leap year, so its first two months are a
        // day out from everyone else's.
        if !is1904, days < 60 { offset += 1 }
        if seconds >= 86_400 { seconds -= 86_400; offset += 1 }
        let time = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        if days == 0, !is1904 { return time }
        let (year, month, day) = civil(offset)
        let date = String(format: "%04d-%02d-%02d", year, month, day)
        return seconds == 0 ? date : "\(date)T\(time)"
    }

    /// Year, month and day from days since 1 January 1970.
    private static func civil(_ days: Int) -> (Int, Int, Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let leapDays = dayOfEra / 1460 - dayOfEra / 36_524 + dayOfEra / 146_096
        let yearOfEra = (dayOfEra - leapDays) / 365
        let daysBefore = 365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100
        let dayOfYear = dayOfEra - daysBefore
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        return (month <= 2 ? year + 1 : year, month, day)
    }

    // MARK: Streams

    private final class SharedStrings: XMLEvents {
        private(set) var values: [String] = []
        private var current = ""
        private var isText = false
        private var phoneticDepth = 0

        override func start(_ name: String, _ attributes: [String: String]) {
            switch name {
            case "si": current = ""
            case "rPh": phoneticDepth += 1
            case "t": isText = phoneticDepth == 0
            default: break
            }
        }

        override func characters(_ text: String) { if isText { current += text } }

        override func end(_ name: String) {
            switch name {
            case "si": values.append(current)
            case "rPh": phoneticDepth -= 1
            case "t": isText = false
            default: break
            }
        }
    }

    private final class SheetEvents: XMLEvents {
        private(set) var rows: [[Int: DataValue]] = []
        private let strings: [String]
        private let dateStyles: Set<Int>
        private let is1904: Bool
        private var row: [Int: DataValue] = [:]
        private var column = -1
        private var type = "n"
        private var isDate = false
        private var text = ""
        private var isValue = false
        private var phoneticDepth = 0

        init(strings: [String], dateStyles: Set<Int>, is1904: Bool, job: ConversionJob) {
            self.strings = strings
            self.dateStyles = dateStyles
            self.is1904 = is1904
            super.init(job: job)
        }

        override func start(_ name: String, _ attributes: [String: String]) {
            switch name {
            case "row":
                row = [:]
                column = -1
            case "c":
                // Cells usually say where they are; those that don't follow on.
                column = attributes["r"].flatMap(Self.column) ?? column + 1
                type = attributes["t"] ?? "n"
                isDate = attributes["s"].flatMap { Int($0) }.map(dateStyles.contains) ?? false
                text = ""
            case "rPh": phoneticDepth += 1
            case "v", "t": isValue = phoneticDepth == 0
            default: break
            }
        }

        override func characters(_ text: String) { if isValue { self.text += text } }

        override func end(_ name: String) {
            switch name {
            case "v", "t": isValue = false
            case "rPh": phoneticDepth -= 1
            case "c": if let value { row[column] = value }
            case "row": if !row.isEmpty { rows.append(row) }
            default: break
            }
        }

        private var value: DataValue? {
            switch type {
            case "s":
                guard let index = Int(text), strings.indices.contains(index) else { return nil }
                return .string(strings[index])
            case "b": return .bool(text == "1")
            case "str", "inlineStr", "d": return text.isEmpty ? nil : .string(text)
            case "e": return .string(text)
            default:
                guard let number = Double(text), number.isFinite else { return text.isEmpty ? nil : .string(text) }
                if isDate, let date = SpreadsheetReader.date(number, is1904: is1904) { return .string(date) }
                return .number(Self.tidy(number, text))
            }
        }

        /// Excel shows 15 digits but stores the 17 of the binary value, so 0.3
        /// can be in the file as 0.29999999999999999.
        private static func tidy(_ number: Double, _ text: String) -> String {
            if DataNumber.isExact(text) { return text }
            if number == number.rounded(), abs(number) < 1e15 { return String(Int64(number)) }
            let short = String(format: "%.15g", number)
            return DataNumber.isJSON(short) ? short : "\(number)"
        }

        private static func column(_ reference: String) -> Int? {
            var result = 0
            for scalar in reference.unicodeScalars.prefix(while: { ("A"..."Z").contains($0) }).prefix(4) {
                result = result * 26 + Int(scalar.value) - 64
            }
            return (1...16_384).contains(result) ? result - 1 : nil
        }
    }
}
