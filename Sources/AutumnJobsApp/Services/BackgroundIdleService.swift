import AppKit

/// Frees the process after the user has closed every app window for a while.
/// Automatic mail collection keeps the process alive. macOS decides whether an
/// idle, invisible app is eligible for App Nap; this service never blocks sleep.
@MainActor
final class BackgroundIdleService: NSObject, NSApplicationDelegate {
    weak var store: AppStore?
    weak var mailInbox: MailInboxStore?
    var openMainWindow: (@MainActor () -> Void)?

    private let hasVisibleWindows: @MainActor () -> Bool
    private let sleep: @MainActor (Duration) async throws -> Void
    private let terminate: @MainActor () -> Void
    private var idleTask: Task<Void, Never>?

    override init() {
        hasVisibleWindows = {
            NSApp.windows.contains { $0.isVisible }
        }
        sleep = { duration in
            try await Task.sleep(for: duration)
        }
        terminate = {
            NSApp.terminate(nil)
        }
        super.init()
    }

    init(
        hasVisibleWindows: @escaping @MainActor () -> Bool,
        sleep: @escaping @MainActor (Duration) async throws -> Void,
        terminate: @escaping @MainActor () -> Void
    ) {
        self.hasVisibleWindows = hasVisibleWindows
        self.sleep = sleep
        self.terminate = terminate
        super.init()
    }

    deinit {
        idleTask?.cancel()
    }

    func attach(store: AppStore, mailInbox: MailInboxStore? = nil) {
        self.store = store
        self.mailInbox = mailInbox
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelIdleTask()
        mailInbox?.stopForApplicationTermination()
        openMainWindow = nil
        NotificationCenter.default.removeObserver(self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Mail polling and the configured idle timer own background lifetime.
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleReopen(hasVisibleWindows: flag)
    }

    @discardableResult
    func handleReopen(hasVisibleWindows: Bool) -> Bool {
        cancelIdleTask()
        guard !hasVisibleWindows, let openMainWindow else { return true }
        openMainWindow()
        return false
    }

    @objc
    private func windowDidBecomeKey(_ notification: Notification) {
        cancelIdleTask()
    }

    @objc
    private func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            // willClose is sent before the window stops being visible.
            await Task.yield()
            self?.scheduleIdleExitIfNeeded()
        }
    }

    func scheduleIdleExitIfNeeded() {
        cancelIdleTask()
        let minutes = store?.settings.backgroundIdleMinutes ?? 0
        guard minutes > 0,
              mailInbox?.keepsApplicationAliveForMail != true,
              !hasVisibleWindows() else { return }

        idleTask = Task { @MainActor [weak self, sleep] in
            do {
                // Do not retain the service throughout the idle delay.
                try await sleep(.seconds(minutes * 60))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.store?.settings.backgroundIdleMinutes ?? 0 > 0,
                  self.mailInbox?.keepsApplicationAliveForMail != true,
                  !self.hasVisibleWindows() else { return }
            self.terminate()
        }
    }

    private func cancelIdleTask() {
        idleTask?.cancel()
        idleTask = nil
    }
}
