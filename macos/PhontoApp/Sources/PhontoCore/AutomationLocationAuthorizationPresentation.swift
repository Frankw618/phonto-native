import AppKit
import Foundation

/// A short-lived helper-owned authorization surface. It is never created by
/// scheduled execution and contains neither rules nor a wallpaper backend.
@MainActor
public final class AutomationLocationAuthorizationPresentation: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let cancelRequest: () -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private var observations: [NSObjectProtocol] = []
    private var deadline: Task<Void, Never>?
    private var finished = false
    public private(set) var cancelled = false

    public init(cancelRequest: @escaping () -> Void) {
        self.cancelRequest = cancelRequest
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 140),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Phonto Automatic Switching"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let message = NSTextField(wrappingLabelWithString: L10n.text("automation.location_permission_wait"))
        message.font = .systemFont(ofSize: NSFont.systemFontSize)
        let button = NSButton(title: L10n.text("ui.common.cancel"), target: self, action: #selector(cancel))
        button.keyEquivalent = "\u{1b}"
        let stack = NSStackView(views: [message, button])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor)
            ])
        }
    }

    public func activate(timeout: Duration = .seconds(15)) async throws {
        guard !cancelled, !Task.isCancelled else { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                for name in [NSApplication.didFinishLaunchingNotification, NSApplication.didBecomeActiveNotification] {
                    observations.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                        Task { @MainActor in self?.checkActivation() }
                    })
                }
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.complete(.failure(BackendFailure(code: "automation_blocked", message: "The authorization helper did not become active.")))
                }
                NSApp.setActivationPolicy(.regular)
                window.center(); window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                checkActivation()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
        guard !cancelled, !Task.isCancelled else { throw CancellationError() }
    }

    public func finish() {
        finished = true
        complete(.failure(CancellationError()))
        window.delegate = nil
        window.close()
    }

    @objc public func cancel() {
        guard !finished else { return }
        cancelled = true
        complete(.failure(CancellationError()))
        cancelRequest()
    }

    public func windowWillClose(_ notification: Notification) { cancel() }

    private func checkActivation() {
        guard !cancelled, NSRunningApplication.current.isFinishedLaunching, NSApp.isActive else { return }
        complete(.success(()))
    }

    private func complete(_ result: Result<Void, any Error>) {
        deadline?.cancel(); deadline = nil
        for token in observations { NotificationCenter.default.removeObserver(token) }
        observations.removeAll()
        let pending = continuation; continuation = nil
        pending?.resume(with: result)
    }
}
