#!/usr/bin/env swift
import Foundation

// Static, dependency-free validation for owned localization resources and docs.
// Upstream source snapshots, legal texts, and generated artifacts are excluded.
let fm = FileManager.default
func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }
let root = canonical(CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent())
var failures: [String] = []
func report(_ message: String) { failures.append(message) }
func relative(_ url: URL, to base: URL = root) -> String {
    let path = canonical(url).path
    let prefix = canonical(base).path + "/"
    guard path.hasPrefix(prefix) else {
        report("Path is outside the expected directory: \(path)")
        return path
    }
    return String(path.dropFirst(prefix.count))
}
func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
    let expression = try! NSRegularExpression(pattern: pattern)
    return expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
}
func capture(_ match: NSTextCheckingResult, _ group: Int, _ text: String) -> String {
    guard let range = Range(match.range(at: group), in: text) else { return "" }
    return String(text[range])
}
func files(_ directory: URL, extension suffix: String) -> [URL] {
    guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                        options: [.skipsHiddenFiles]) else { return [] }
    return enumerator.compactMap { $0 as? URL }.filter {
        $0.pathExtension == suffix && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
    }.map(canonical).sorted { $0.path < $1.path }
}
func dictionary(_ url: URL) throws -> [String: Any] {
    let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil)
    guard let result = value as? [String: Any] else {
        throw NSError(domain: "LocalizationCheck", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Expected a dictionary at \(relative(url))"])
    }
    return result
}
func parity(_ first: Set<String>, _ second: Set<String>, _ context: String) {
    if first != second {
        report("\(context): only en-US: \(first.subtracting(second).sorted()); only zh-Hans: \(second.subtracting(first).sorted())")
    }
}
func namedArguments(_ text: String) -> Set<String> {
    Set(matches(#"\{([a-z_]+)\}"#, text).map { capture($0, 1, text) })
}

// Compare argument positions and ABI types, allowing translations to reorder
// arguments with positional specifiers. Literal %% never consumes an argument.
func printfSignature(_ text: String, _ context: String) -> [Int: String] {
    let pattern = #"^%(?:([1-9][0-9]*)\$)?[-+ #0']*[0-9]*(?:\.[0-9]+)?(hh|ll|h|l|L|z|t|j)?([@diuoxXfFeEgGaAcCsSp])"#
    var result: [Int: String] = [:]
    var next = 1
    var cursor = text.startIndex
    while cursor < text.endIndex {
        guard text[cursor] == "%" else { cursor = text.index(after: cursor); continue }
        let tail = String(text[cursor...])
        if tail.hasPrefix("%%") { cursor = text.index(cursor, offsetBy: 2); continue }
        if let plural = matches(#"^%#@([A-Za-z_][A-Za-z0-9_]*)@"#, tail).first {
            result[next] = "plural:" + capture(plural, 1, tail)
            next += 1
            cursor = text.index(cursor, offsetBy: plural.range.length)
            continue
        }
        guard let token = matches(pattern, tail).first else {
            report("\(context): invalid or unsupported printf specifier near \(tail.prefix(24))")
            cursor = text.index(after: cursor)
            continue
        }
        let position = Int(capture(token, 1, tail)) ?? next
        let length = capture(token, 2, tail)
        let conversion = capture(token, 3, tail)
        let kind: String
        switch conversion {
        case "d", "i": kind = "signed:" + length
        case "u", "o", "x", "X": kind = "unsigned:" + length
        case "f", "F", "e", "E", "g", "G", "a", "A": kind = length == "L" ? "long-double" : "double"
        default: kind = length + conversion
        }
        if let old = result[position], old != kind { report("\(context): conflicting types for printf argument \(position)") }
        result[position] = kind
        if capture(token, 1, tail).isEmpty { next += 1 }
        cursor = text.index(cursor, offsetBy: token.range.length)
    }
    return result
}

let resourceRoot = root.appendingPathComponent("macos/PhontoApp/Sources/PhontoCore/Resources")
var strings: [String: [String: String]] = [:]
var plurals: [String: [String: Any]] = [:]
for language in ["en-US", "zh-Hans"] {
    for table in ["Localizable", "InfoPlist"] {
        let url = resourceRoot.appendingPathComponent("\(language).lproj/\(table).strings")
        do {
            let object = try dictionary(url)
            guard let values = object as? [String: String] else {
                report("\(relative(url)): every value must be a string"); continue
            }
            strings[language + "/" + table] = values
            let source = try read(url)
            let keys = matches(#"(?m)^\s*\"((?:[^\"\\]|\\.)*)\"\s*="#, source).map { capture($0, 1, source) }
            if Set(keys).count != keys.count { report("\(relative(url)): duplicate string keys") }
        } catch { report("\(relative(url)): \(error.localizedDescription)") }
    }
    let url = resourceRoot.appendingPathComponent("\(language).lproj/Localizable.stringsdict")
    do { plurals[language] = try dictionary(url) }
    catch { report("\(relative(url)): \(error.localizedDescription)") }
}
for table in ["Localizable", "InfoPlist"] {
    let english = strings["en-US/" + table] ?? [:]
    let chinese = strings["zh-Hans/" + table] ?? [:]
    parity(Set(english.keys), Set(chinese.keys), table + ".strings keys")
    for key in Set(english.keys).intersection(chinese.keys).sorted() {
        let en = english[key]!, zh = chinese[key]!
        if printfSignature(en, key + " en-US") != printfSignature(zh, key + " zh-Hans") {
            report("\(key): printf argument types or positions differ between languages")
        }
        if namedArguments(en) != namedArguments(zh) { report("\(key): named placeholders differ between languages") }
    }
}
let pluralKeys = Set((plurals["en-US"] ?? [:]).keys)
parity(pluralKeys, Set((plurals["zh-Hans"] ?? [:]).keys), "Localizable.stringsdict keys")
for key in pluralKeys.sorted() {
    var reference: [String: String] = [:]
    for language in ["en-US", "zh-Hans"] {
        guard let entry = plurals[language]?[key] as? [String: Any],
              let format = entry["NSStringLocalizedFormatKey"] as? String else {
            report("\(language) \(key): invalid plural entry"); continue
        }
        let variables = Set(entry.keys).subtracting(["NSStringLocalizedFormatKey"])
        let tokens = Set(matches(#"%#@([A-Za-z_][A-Za-z0-9_]*)@"#, format).map { capture($0, 1, format) })
        if tokens != variables { report("\(language) \(key): plural format tokens do not match rule names") }
        var description: [String: String] = ["format": String(describing: printfSignature(format, key).sorted { $0.key < $1.key })]
        for variable in variables.sorted() {
            guard let rule = entry[variable] as? [String: String],
                  rule["NSStringFormatSpecTypeKey"] == "NSStringPluralRuleType",
                  let valueType = rule["NSStringFormatValueTypeKey"], let other = rule["other"] else {
                report("\(language) \(key).\(variable): invalid plural rule or missing other form"); continue
            }
            description[variable] = valueType
            if !["d", "ld", "lld", "u", "lu", "llu"].contains(valueType) {
                report("\(language) \(key).\(variable): unsupported plural count type \(valueType)")
            }
            let expected = printfSignature("%" + valueType, key)
            let categories = Set(rule.keys).subtracting(["NSStringFormatSpecTypeKey", "NSStringFormatValueTypeKey"])
            if !categories.isSubset(of: ["zero", "one", "two", "few", "many", "other"]) {
                report("\(language) \(key).\(variable): unknown plural categories")
            }
            for category in categories {
                let signature = printfSignature(rule[category]!, "\(language) \(key).\(category)")
                if !signature.isEmpty && signature != expected { report("\(language) \(key).\(category): plural count has the wrong printf type") }
                if namedArguments(rule[category]!) != namedArguments(other) { report("\(language) \(key).\(category): plural named placeholders differ") }
            }
        }
        if language == "en-US" { reference = description }
        else if description != reference { report("\(key): plural rule names, count types, or format arguments differ between languages") }
    }
}
let knownKeys = Set((strings["en-US/Localizable"] ?? [:]).keys).union(pluralKeys)
let duplicateTables = Set((strings["en-US/Localizable"] ?? [:]).keys).intersection(pluralKeys)
if !duplicateTables.isEmpty { report("Keys appear in both .strings and .stringsdict: \(duplicateTables.sorted())") }

// Read one argument without evaluating Swift. Nested expressions and quoted
// strings are preserved so literal and ternary key choices can be checked.
func firstArgument(_ source: String, after start: String.Index) -> String {
    var cursor = start
    var depth = 0
    var quoted = false
    var escaped = false
    while cursor < source.endIndex {
        let character = source[cursor]
        if quoted {
            if escaped { escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "\"" { quoted = false }
        } else if character == "\"" { quoted = true }
        else if "([{".contains(character) { depth += 1 }
        else if ")]}".contains(character) {
            if depth == 0 { break }
            depth -= 1
        } else if character == "," && depth == 0 { break }
        cursor = source.index(after: cursor)
    }
    return String(source[start..<cursor]).trimmingCharacters(in: .whitespacesAndNewlines)
}
func literals(_ expression: String) -> [String] {
    matches(#"\"((?:[^\"\\]|\\.)*)\""#, expression).map { capture($0, 1, expression) }
}
func boundedKeys(_ expression: String) -> [String]? {
    if let literal = matches(#"^\s*\"((?:[^\"\\]|\\.)*)\"\s*$"#, expression).first {
        return [capture(literal, 1, expression)]
    }
    if let choice = matches(#"(?s)^.+\?\s*\"((?:[^\"\\]|\\.)*)\"\s*:\s*\"((?:[^\"\\]|\\.)*)\"\s*$"#, expression).first {
        return [capture(choice, 1, expression), capture(choice, 2, expression)]
    }
    return nil
}
let dynamicPrefixes: [String: [String]] = [
    "PhontoManager/Stores/AppStore+Analysis.swift": ["ui.analysis."],
    "PhontoManager/Views/StorageDetailsView.swift": ["ui.storage.delete_"],
]
let swiftRoot = root.appendingPathComponent("macos/PhontoApp/Sources")
var callCount = 0
for url in files(swiftRoot, extension: "swift") {
    do {
        let source = try read(url)
        for match in matches(#"\bL10n\.(?:text|format|plural)\s*\("#, source) {
            guard let range = Range(match.range, in: source) else { continue }
            let argument = firstArgument(source, after: range.upperBound)
            var keys = boundedKeys(argument) ?? []
            if argument == "key" {
                let before = String(source[..<range.lowerBound])
                if let declaration = matches(#"\blet\s+key\s*="#, before).last,
                   let declarationRange = Range(declaration.range, in: before) {
                    let expression = replacing(#"\n\s*return\s*$"#, in: String(before[declarationRange.upperBound...]), with: "")
                    keys = boundedKeys(expression) ?? []
                }
                let name = relative(url, to: swiftRoot)
                let prefixes = dynamicPrefixes[name] ?? []
                if prefixes.isEmpty || keys.contains(where: { key in !prefixes.contains(where: key.hasPrefix) }) {
                    report("\(relative(url)): dynamic localization key is outside its declared prefix set")
                }
            }
            if keys.isEmpty { report("\(relative(url)): localization key cannot be statically checked: \(argument)") }
            for key in keys {
                if key.contains("\\(") { report("\(relative(url)): interpolated localization keys require an explicit bounded mapping: \(key)") }
                else if !knownKeys.contains(key) { report("\(relative(url)): unknown localization key \(key)") }
            }
            callCount += 1
        }
    } catch { report("\(relative(url)): \(error.localizedDescription)") }
}
var backendKeys = Set<String>()
for url in files(root.appendingPathComponent("src"), extension: "rs") where !url.lastPathComponent.hasSuffix("tests.rs") {
    do {
        let source = try read(url)
        for match in matches(#"UserDetail::new\s*\(\s*\"([^\"]+)\""#, source) {
            let key = capture(match, 1, source)
            backendKeys.insert(key)
            if !knownKeys.contains(key) { report("\(relative(url)): backend emits unknown localization key \(key)") }
        }
    } catch { report("\(relative(url)): \(error.localizedDescription)") }
}

// Check actual Markdown links, never plain code spans containing historical
// artifact paths. Preserve the original upstream documents and legal copies.
func withoutFences(_ text: String) -> String {
    var fence: Character?
    var length = 0
    return text.components(separatedBy: .newlines).map { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let first = trimmed.first, first == "`" || first == "~" {
            let count = trimmed.prefix(while: { $0 == first }).count
            if count >= 3 {
                if fence == nil { fence = first; length = count }
                else if fence == first && count >= length { fence = nil }
                return ""
            }
        }
        return fence == nil ? line : ""
    }.joined(separator: "\n")
}
func replacing(_ pattern: String, in text: String, with replacement: String) -> String {
    let expression = try! NSRegularExpression(pattern: pattern)
    return expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
}
func anchors(_ text: String) -> Set<String> {
    let clean = withoutFences(text)
    var result = Set<String>()
    var occurrences: [String: Int] = [:]
    for match in matches(#"(?m)^ {0,3}#{1,6}\s+(.+?)\s*#*\s*$"#, clean) {
        var heading = capture(match, 1, clean)
        heading = replacing(#"\[([^\]]+)\]\([^)]*\)"#, in: heading, with: "$1")
        heading = replacing(#"<[^>]+>"#, in: heading, with: "")
        heading = heading.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                || $0 == "-" || $0 == "_" || $0 == " "
        }.map(String.init).joined().replacingOccurrences(of: " ", with: "-")
        let occurrence = occurrences[heading, default: 0]
        occurrences[heading] = occurrence + 1
        result.insert(occurrence == 0 ? heading : "\(heading)-\(occurrence)")
    }
    for match in matches(#"<(?:a|[hH][1-6])\b[^>]*(?:id|name)=[\"']([^\"']+)[\"']"#, clean) {
        result.insert(capture(match, 1, clean))
    }
    return result
}
var markdown = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.filter {
    $0.pathExtension == "md" && $0.lastPathComponent != "THIRD_PARTY_NOTICES.md"
} ?? []
markdown += files(root.appendingPathComponent("docs"), extension: "md").filter {
    !$0.path.contains("/docs/upstream/") || $0.lastPathComponent == "ORIGIN.md"
}
markdown += files(root.appendingPathComponent("macos/PhontoApp/Artwork"), extension: "md")
markdown += files(root.appendingPathComponent("macos/PhontoApp/Tests"), extension: "md")
var linkCount = 0
for url in markdown.sorted(by: { $0.path < $1.path }) {
    do {
        let text = replacing(#"(`+)[^`]*?\1"#, in: withoutFences(try read(url)), with: "")
        var destinations = matches(#"!?\[[^\]\n]*\]\(\s*(<[^>]*>|[^\s)]+)(?:\s+[\"'][^\"']*[\"'])?\s*\)"#, text).map { capture($0, 1, text) }
        destinations += matches(#"(?m)^ {0,3}\[[^\]]+\]:\s*(<[^>]*>|[^\s]+)"#, text).map { capture($0, 1, text) }
        for raw in destinations {
            let destination = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            if !matches(#"^[A-Za-z][A-Za-z0-9+.-]*:"#, destination).isEmpty || destination.hasPrefix("//") { continue }
            let parts = destination.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let path = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let target = canonical(path.isEmpty ? url : (path.hasPrefix("/") ? root.appendingPathComponent(String(path.dropFirst())) : url.deletingLastPathComponent().appendingPathComponent(path)))
            guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
                report("\(relative(url)): local link leaves the repository: \(destination)"); continue
            }
            guard fm.fileExists(atPath: target.path) else {
                report("\(relative(url)): missing local link target \(destination)"); continue
            }
            if parts.count == 2, !parts[1].isEmpty, target.pathExtension == "md" {
                let anchor = String(parts[1]).removingPercentEncoding ?? String(parts[1])
                if !anchors(try read(target)).contains(anchor) { report("\(relative(url)): missing Markdown anchor \(destination)") }
            }
            linkCount += 1
        }
    } catch { report("\(relative(url)): \(error.localizedDescription)") }
}
do {
    let source = try read(root.appendingPathComponent("script/support/Source.swift"))
    guard let declaration = matches(#"(?s)\blet\s+sourceFiles\s*=\s*\[([^\]]+)\]"#, source).first else {
        throw NSError(domain: "LocalizationCheck", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing source archive file allow-list"])
    }
    let entries = Set(literals(capture(declaration, 1, source)))
    if !entries.contains("MAINTENANCE.md") || entries.contains("MAINTENANCE.zh-CN.md") {
        report("script/support/Source.swift: source archive must include the renamed MAINTENANCE.md")
    }
} catch { report(error.localizedDescription) }

if failures.isEmpty {
    print("Localization and documentation checks passed: \(knownKeys.count) keys, \(callCount) Swift calls, \(backendKeys.count) backend keys, \(linkCount) local links in \(markdown.count) owned Markdown files.")
} else {
    for failure in failures { FileHandle.standardError.write(Data(("error: " + failure + "\n").utf8)) }
    FileHandle.standardError.write(Data(("Localization/documentation checks failed: \(failures.count) issue(s).\n").utf8))
    exit(1)
}
