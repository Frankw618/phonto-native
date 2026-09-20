import AppKit
import SwiftUI
import PhontoCore
import Testing

/// Set PHONTO_TEST_LANGUAGE when launching a separate UI test process. Never
/// change language between tests: native framework bundles cache their lookup.
@MainActor enum LayoutTestSupport {
    private static let configured: Void = {
        if let requested = ProcessInfo.processInfo.environment["PHONTO_TEST_LANGUAGE"] {
            precondition(["en-US", "zh-Hans"].contains(requested), "Unsupported UI test language")
            var domain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            domain["AppleLanguages"] = [requested]
            UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            AppLanguage.bootstrap()
        }
    }()

    static func prepareApplication() {
        _ = configured
        _ = NSApplication.shared
    }

    static func mount<Content: View>(_ content: Content, size: CGSize) -> (host: NSHostingView<Content>, window: NSWindow) {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return (host, window)
    }

    static func unmount(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    /// Optional review artifacts use synthetic fixtures and stay outside the
    /// source tree. Exact pixel matching is deliberately not an acceptance test.
    static func snapshot(_ host: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["PHONTO_UI_SNAPSHOT_DIRECTORY"] else { return }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let destination = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(AppLanguage.current.rawValue)-\(name).png")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination)
    }
}
