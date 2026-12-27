import AppKit
import ApplicationServices

/// Keeps cached previews current while no bubble is open. Watches the frontmost app and
/// re-captures its focused window when the title changes (e.g. switching browser tabs),
/// when focus moves to another window, and when a window is minimized or restored.
@MainActor
final class WindowTracker {
    /// Called after a window's cached image was refreshed.
    var onRefresh: ((CGWindowID) -> Void)?

    private var observer: AXObserver?
    private var axApp: AXUIElement?
    private var pid: pid_t = 0
    private var pending: [DispatchWorkItem] = []
    private var firstPending: Date?

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app else { return }
                self.attach(app.processIdentifier)
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication { attach(app.processIdentifier) }
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        axApp = nil
        pid = 0
        cancelPending()
    }

    private func attach(_ newPID: pid_t, retry: Bool = true) {
        if newPID == pid, observer != nil { schedule(); return }
        detach()
        guard newPID != getpid(), AXIsProcessTrusted() else { return }
        pid = newPID

        let app = AXUIElementCreateApplication(newPID)
        AXUIElementSetMessagingTimeout(app, 0.5)  // never hang on an unresponsive app
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, name, refcon in
            guard let refcon else { return }
            let me = Unmanaged<WindowTracker>.fromOpaque(refcon).takeUnretainedValue()
            let minimized = name as String == kAXWindowMiniaturizedNotification
            MainActor.assumeIsolated {
                if minimized, let id = element.windowID { me.refresh(id) } else { me.schedule() }
            }
        }
        guard AXObserverCreate(newPID, callback, &obs) == .success, let obs else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var registered = false
        for name in [kAXTitleChangedNotification, kAXFocusedWindowChangedNotification,
                     kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification] {
            if AXObserverAddNotification(obs, app, name as CFString, refcon) == .success { registered = true }
        }
        guard registered else {
            // Apps that are still launching refuse observers for a moment.
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.pid == newPID, self.observer == nil else { return }
                    self.attach(newPID, retry: false)
                }
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observer = obs
        axApp = app
        schedule()
    }

    private func cancelPending() {
        pending.forEach { $0.cancel() }
        pending = []
        firstPending = nil
    }

    /// Captures shortly after the change, then once more after the content had time to load.
    /// Bursts are coalesced, but constant title changes can't postpone the capture forever.
    private func schedule() {
        if let first = firstPending, Date().timeIntervalSince(first) > 1 { return }
        let first = firstPending ?? Date()
        cancelPending()
        firstPending = first
        for (delay, last) in [(0.25, false), (1.5, true)] {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if last { self.firstPending = nil }
                    if let id = self.axApp?.element(kAXFocusedWindowAttribute)?.windowID { self.refresh(id) }
                }
            }
            pending.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func refresh(_ id: CGWindowID) {
        guard Pref.isEnabled, CGPreflightScreenCaptureAccess() else { return }
        Task { @MainActor in
            if await WindowProvider.shared.refreshCache(id) { self.onRefresh?(id) }
        }
    }
}
