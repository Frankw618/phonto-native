import Foundation

// Preserve the compiler's macOS icon declarations instead of guessing which
// standalone fallback files a particular Xcode release emits.
guard CommandLine.arguments.count == 3 else { fatalError("Expected app Info.plist and actool metadata") }
let appURL = URL(fileURLWithPath: CommandLine.arguments[1])
let iconURL = URL(fileURLWithPath: CommandLine.arguments[2])
func dictionary(_ url: URL) throws -> [String: Any] {
    guard let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else {
        throw NSError(domain: "PhontoBuild", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid property list: \(url.lastPathComponent)"])
    }
    return value
}
var app = try dictionary(appURL)
let icon = try dictionary(iconURL)
guard icon["CFBundleIconName"] as? String == "AppIcon" else {
    fatalError("actool did not declare the layered AppIcon asset")
}
for (key, value) in icon {
    guard key.hasPrefix("CFBundleIcon") else { fatalError("Unexpected icon metadata key: \(key)") }
    app[key] = value
}
let data = try PropertyListSerialization.data(fromPropertyList: app, format: .xml, options: 0)
try data.write(to: appURL, options: .atomic)
