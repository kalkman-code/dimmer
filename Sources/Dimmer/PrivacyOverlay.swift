import AppKit

struct PrivacyOverlayState: Equatable {
    var privacyBlur: Bool
    var strength: Double
    var smoke: Double
    var reduceTransparency: Bool
}

struct PrivacyOverlayScreen: Equatable {
    var displayID: CGDirectDisplayID
    var frame: NSRect
}

@MainActor
protocol PrivacyBlurWindowHandle: AnyObject {
    var frame: NSRect { get }
    var isVisible: Bool { get }
    func setFrame(_ frame: NSRect)
    func apply(alpha: CGFloat, smoke: Double, reduceTransparency: Bool)
    func orderFront()
    func dismiss()
    func close()
    func describe() -> String
}

@MainActor
protocol PrivacyBlurWindowFactory: AnyObject {
    func screens() -> [PrivacyOverlayScreen]
    func makeWindow(for screen: PrivacyOverlayScreen) -> any PrivacyBlurWindowHandle
}

@MainActor
protocol PrivacyBlurOverlay: AnyObject {
    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool)
    func describe() -> String
    func stop()
}

extension PrivacyBlurOverlay {
    func describe() -> String { "visibility unavailable" }
}

@MainActor
final class DimmerBlurOverlayManager: PrivacyBlurOverlay {
    private let factory: any PrivacyBlurWindowFactory
    private let notificationCenter: NotificationCenter
    private var windows: [CGDirectDisplayID: any PrivacyBlurWindowHandle] = [:]
    private var appliedStates: [CGDirectDisplayID: PrivacyOverlayState] = [:]
    private var lastState: PrivacyOverlayState?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var spaceObserver: NSObjectProtocol?

    init(factory: (any PrivacyBlurWindowFactory)? = nil, notificationCenter: NotificationCenter = .default) {
        self.factory = factory ?? AppKitPrivacyBlurWindowFactory()
        self.notificationCenter = notificationCenter
        screenObserver = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileCurrentState()
            }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileCurrentState()
            }
        }
    }

    deinit {
        if let screenObserver { notificationCenter.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
    }

    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool) {
        let state = PrivacyOverlayState(
            privacyBlur: privacyBlur,
            strength: strength,
            smoke: smoke,
            reduceTransparency: reduceTransparency
        )
        reconcile(state)
    }

    private func reconcileCurrentState() {
        guard let lastState else { return }
        reconcile(lastState)
    }

    private func reconcile(_ state: PrivacyOverlayState) {
        // Mirroring and some display adapters can report one display ID twice.
        let activeScreens = Dictionary(
            factory.screens().map { ($0.displayID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for displayID in Array(windows.keys) where activeScreens[displayID] == nil {
            windows.removeValue(forKey: displayID)?.close()
            appliedStates.removeValue(forKey: displayID)
        }
        guard state.privacyBlur else {
            if lastState?.privacyBlur != false || windows.values.contains(where: \.isVisible) {
                dismiss()
            }
            lastState = state
            return
        }
        let alpha = VeilAppearance.opacity(strength: state.strength, reduceTransparency: state.reduceTransparency)
        for (displayID, screen) in activeScreens {
            let window: any PrivacyBlurWindowHandle
            if let existing = windows[displayID] {
                window = existing
            } else {
                let created = factory.makeWindow(for: screen)
                windows[displayID] = created
                window = created
            }
            if window.frame != screen.frame {
                window.setFrame(screen.frame)
            }
            if appliedStates[displayID] != state {
                window.apply(alpha: alpha, smoke: state.smoke, reduceTransparency: state.reduceTransparency)
                appliedStates[displayID] = state
            }
            if !window.isVisible {
                window.orderFront()
            }
        }
        lastState = state
    }

    // For the log: what is really on screen, so a snap that shows nothing can be told apart from a
    // detector that never fired. The sampler reads this in Release too.
    func describe() -> String {
        windows.values.map { $0.describe() }
            .joined(separator: "; ").ifEmpty("no windows")
    }

    func dismiss() {
        windows.values.forEach { $0.dismiss() }
        appliedStates.removeAll()
    }

    func stop() {
        windows.values.forEach { $0.close() }
        windows.removeAll()
        appliedStates.removeAll()
        lastState = nil
    }
}

@MainActor
private final class AppKitPrivacyBlurWindowFactory: PrivacyBlurWindowFactory {
    func screens() -> [PrivacyOverlayScreen] {
        NSScreen.screens.compactMap { screen in
            screen.displayID.map { PrivacyOverlayScreen(displayID: $0, frame: screen.frame) }
        }
    }

    func makeWindow(for screen: PrivacyOverlayScreen) -> any PrivacyBlurWindowHandle {
        let matched = NSScreen.screens.first { $0.displayID == screen.displayID }
        let blurView = DimmerBlurView(frame: screen.frame)
        let window = DimmerBlurWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: matched
        )
        window.contentView = blurView
        window.blurView = blurView
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return AppKitPrivacyBlurWindowHandle(window: window)
    }
}

@MainActor
private final class AppKitPrivacyBlurWindowHandle: PrivacyBlurWindowHandle {
    private let window: DimmerBlurWindow

    init(window: DimmerBlurWindow) {
        self.window = window
    }

    var frame: NSRect { window.frame }
    var isVisible: Bool { window.isVisible }

    func setFrame(_ frame: NSRect) {
        window.setFrame(frame, display: false)
    }

    func apply(alpha: CGFloat, smoke: Double, reduceTransparency: Bool) {
        window.alphaValue = alpha
        window.isOpaque = reduceTransparency
        window.backgroundColor = reduceTransparency ? VeilAppearance.opaqueColour(smoke: smoke) : .clear
        window.blurView.update(smoke: smoke, reduceTransparency: reduceTransparency)
        window.ignoresMouseEvents = true
    }

    func orderFront() {
        window.orderFrontRegardless()
    }

    func dismiss() {
        window.orderOut(nil)
        window.alphaValue = 0
    }

    func close() {
        window.close()
    }

    func describe() -> String {
        let server = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
            as? [[String: Any]])?.first
        func field(_ key: CFString) -> String { server?[key as String].map { "\($0)" } ?? "nil" }
        let local: String = "visible=\(window.isVisible) onScreen=\(window.isOnActiveSpace) alpha=\(window.blurView.alphaValue)"
            + " windowAlpha=\(window.alphaValue) occluded=\(!window.occlusionState.contains(.visible))"
        let state: String = " frame=\(NSStringFromRect(window.frame)) blurState=\(window.blurView.state.rawValue)"
            + " tint=\(window.blurView.tintAlpha)"
        let remote: String = " server[onscreen=\(field(kCGWindowIsOnscreen)) alpha=\(field(kCGWindowAlpha))"
            + " layer=\(field(kCGWindowLayer)) bounds=\(field(kCGWindowBounds))]"
        return local + state + remote
    }
}

@MainActor
private final class DimmerBlurWindow: NSWindow {
    var blurView: DimmerBlurView!

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class DimmerBlurView: NSVisualEffectView {
    // Smoke: black laid over the same blur, so the veil darkens but still shows soft shapes beneath.
    private let tint = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor.black.cgColor
        tint.alphaValue = 0
        tint.frame = bounds
        tint.autoresizingMask = [.width, .height]
        addSubview(tint)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var tintAlpha: CGFloat { tint.alphaValue }

    func update(smoke: Double, reduceTransparency: Bool) {
        tint.layer?.backgroundColor = reduceTransparency ? VeilAppearance.opaqueColour(smoke: smoke).cgColor : NSColor.black.cgColor
        tint.alphaValue = reduceTransparency ? 1 : min(max(smoke, 0), 1) * SnapSettings.maximumSmoke
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
