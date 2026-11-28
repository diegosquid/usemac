import Foundation
import XCTest

/// The app's interface is translated with classic .strings files whose keys are the English text
/// (`Assets/Localization/<language>.lproj/Localizable.strings`), which `scripts/bundle-app.sh` copies into
/// UseMac.app. A missing or mistyped key only shows the English text, but a translation whose format specifiers
/// differ from its key's can crash the app when SwiftUI or `String(localized:)` formats it. These tests read the
/// files from the repository: each must parse, with no empty value and no duplicate key, and every translation must
/// keep its key's format specifiers in the same order. `scripts/check-localization.py` checks the keys against the
/// code.
final class LocalizationTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests/UseMacTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root

    private static let localizationDir = "Assets/Localization"
    private static let bundleScript = "scripts/bundle-app.sh"
    /// Every language the app ships. English is the development language: its keys are the English text.
    private static let languages = ["en", "pt-BR"]

    /// A printf-style format specifier, as `String(format:)` reads one (`%@`, `%lld`, `%1$@`, `%.1f`, `%%`).
    private static let specifierPattern =
        #"%(?:\d+\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA%]"#

    private struct Entry {
        let key: String
        let value: String
        let line: Int
    }

    private struct ParseError: Error, CustomStringConvertible {
        let description: String
    }

    // MARK: - The files

    func testEveryShippedLanguageHasAStringsFile() throws {
        let folder = Self.repoRoot.appendingPathComponent(Self.localizationDir)
        let found = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".lproj") }
            .map { String($0.dropLast(".lproj".count)) }
        XCTAssertEqual(
            Set(found),
            Set(Self.languages),
            "\(Self.localizationDir) should hold one .lproj folder per language in LocalizationTests.languages"
        )
        for language in Self.languages {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: Self.repoRoot.appendingPathComponent(Self.path(language)).path),
                "Missing \(Self.path(language))"
            )
        }
    }

    func testStringsFilesParseWithoutEmptyValuesOrDuplicateKeys() throws {
        for language in Self.languages {
            let file = Self.path(language)
            let text = try String(contentsOf: Self.repoRoot.appendingPathComponent(file), encoding: .utf8)
            let entries = try Self.parse(text, file: file)
            var seen: [String: Int] = [:]
            for entry in entries {
                XCTAssertFalse(entry.key.isEmpty, "\(file):\(entry.line): empty key")
                XCTAssertFalse(
                    entry.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(file):\(entry.line): empty value for \"\(entry.key)\""
                )
                if let first = seen[entry.key] {
                    XCTFail("\(file):\(entry.line): duplicate key \"\(entry.key)\" (first on line \(first))")
                }
                seen[entry.key] = seen[entry.key] ?? entry.line
            }

            // The system reads the file the same way (an empty table has nothing to compare).
            guard !entries.isEmpty else { continue }
            let plist = try PropertyListSerialization.propertyList(from: Data(text.utf8), options: [], format: nil)
            let table = try XCTUnwrap(plist as? [String: String], "\(file) should read as a table of strings")
            XCTAssertEqual(table.count, seen.count, "\(file): the system reads a different number of entries")
            for entry in entries where table[entry.key] != entry.value {
                XCTFail("\(file):\(entry.line): the system reads \"\(entry.key)\" differently")
            }
        }
    }

    func testTranslationsKeepTheKeysFormatSpecifiersInOrder() throws {
        for language in Self.languages {
            let file = Self.path(language)
            let text = try String(contentsOf: Self.repoRoot.appendingPathComponent(file), encoding: .utf8)
            for entry in try Self.parse(text, file: file) {
                let expected = Self.formatSpecifiers(in: entry.key)
                let actual = Self.formatSpecifiers(in: entry.value)
                XCTAssertEqual(
                    actual,
                    expected,
                    "\(file):\(entry.line): \"\(entry.value)\" must have the format specifiers of its key \"\(entry.key)\", in the same order"
                )
            }
        }
    }

    func testFormatSpecifiersAreFound() {
        XCTAssertEqual(Self.formatSpecifiers(in: "Step %lld of %lld"), ["%lld", "%lld"])
        XCTAssertEqual(Self.formatSpecifiers(in: "“%@” · %1$@ · %.1f%%"), ["%@", "%1$@", "%.1f"])
        XCTAssertEqual(Self.formatSpecifiers(in: "No specifiers here"), [])
    }

    // MARK: - The app bundle

    func testTheAppBundleShipsEveryLanguage() throws {
        let script = try String(contentsOf: Self.repoRoot.appendingPathComponent(Self.bundleScript), encoding: .utf8)
        XCTAssertTrue(
            script.contains("\(Self.localizationDir)/\"*.lproj"),
            "\(Self.bundleScript) should copy \(Self.localizationDir)/*.lproj into Contents/Resources"
        )
        let declared = try XCTUnwrap(
            script.components(separatedBy: "<key>CFBundleLocalizations</key>").dropFirst().first?
                .components(separatedBy: "</array>").first,
            "The Info.plist in \(Self.bundleScript) should declare CFBundleLocalizations"
        )
        for language in Self.languages {
            XCTAssertTrue(
                declared.contains("<string>\(language)</string>"),
                "CFBundleLocalizations in \(Self.bundleScript) should list \(language)"
            )
        }
    }

    // MARK: - Helpers

    private static func path(_ language: String) -> String {
        "\(localizationDir)/\(language).lproj/Localizable.strings"
    }

    private static func formatSpecifiers(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: specifierPattern) else {
            XCTFail("Invalid pattern \(specifierPattern)")
            return []
        }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
            .filter { $0 != "%%" }
    }

    /// Reads a .strings file strictly: `"key" = "value";` pairs, with `/* */` and `//` comments between them.
    private static func parse(_ text: String, file: String) throws -> [Entry] {
        let scalars = Array(text.unicodeScalars)
        var index = 0
        var line = 1
        var entries: [Entry] = []

        func failure(_ message: String) -> ParseError {
            ParseError(description: "\(file):\(line): \(message)")
        }

        func skipSpaceAndComments() throws {
            while index < scalars.count {
                let scalar = scalars[index]
                if scalar == "\n" {
                    line += 1
                    index += 1
                } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    index += 1
                } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                    index += 2
                    while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") {
                        if scalars[index] == "\n" { line += 1 }
                        index += 1
                    }
                    guard index + 1 < scalars.count else { throw failure("unterminated comment") }
                    index += 2
                } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "/" {
                    while index < scalars.count, scalars[index] != "\n" {
                        index += 1
                    }
                } else {
                    return
                }
            }
        }

        func readString() throws -> String {
            guard index < scalars.count, scalars[index] == "\"" else { throw failure("expected a quoted string") }
            index += 1
            var result = String.UnicodeScalarView()
            while true {
                guard index < scalars.count else { throw failure("unterminated string") }
                let scalar = scalars[index]
                if scalar == "\"" {
                    index += 1
                    return String(result)
                }
                if scalar == "\\" {
                    guard index + 1 < scalars.count else { throw failure("unterminated string") }
                    let escaped = scalars[index + 1]
                    index += 2
                    switch escaped {
                    case "n": result.append("\n")
                    case "t": result.append("\t")
                    case "r": result.append("\r")
                    case "\"", "\\", "'": result.append(escaped)
                    case "U", "u":
                        let digits = String(String.UnicodeScalarView(scalars[index..<min(index + 4, scalars.count)]))
                        guard digits.count == 4, let code = UInt32(digits, radix: 16), let decoded = Unicode.Scalar(code) else {
                            throw failure("bad \\U escape")
                        }
                        result.append(decoded)
                        index += 4
                    default:
                        throw failure("unknown escape \\\(escaped)")
                    }
                    continue
                }
                if scalar == "\n" { line += 1 }
                result.append(scalar)
                index += 1
            }
        }

        while true {
            try skipSpaceAndComments()
            guard index < scalars.count else { break }
            let entryLine = line
            let key = try readString()
            try skipSpaceAndComments()
            guard index < scalars.count, scalars[index] == "=" else { throw failure("expected = after \"\(key)\"") }
            index += 1
            try skipSpaceAndComments()
            let value = try readString()
            try skipSpaceAndComments()
            guard index < scalars.count, scalars[index] == ";" else {
                throw failure("expected ; after the value of \"\(key)\"")
            }
            index += 1
            entries.append(Entry(key: key, value: value, line: entryLine))
        }
        return entries
    }
}
