import AppKit
import Combine
import QuartzCore
import SwiftUI

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isBuiltIn: Bool

    var aspectLabel: String {
        guard pixelHeight > 0 else { return "?" }
        let ratio = Double(pixelWidth) / Double(pixelHeight)
        let known: [(String, Double)] = [("16:9", 16 / 9), ("16:10", 16 / 10), ("21:9", 64 / 27),
                                         ("32:9", 32 / 9), ("4:3", 4 / 3), ("3:2", 3 / 2)]
        if let match = known.first(where: { abs($0.1 - ratio) / $0.1 < 0.03 }) { return match.0 }
        return String(format: "%.2f:1", ratio)
    }

    var summary: String {
        "\(name) · \(pixelWidth)×\(pixelHeight) @ \(formatFPS(refreshRate.rounded())) Hz · \(aspectLabel)"
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

/// Tracks connected displays and their native pixel size and refresh rate; republishes on any
/// arrangement, resolution or hot-plug change.
final class DisplayManager: ObservableObject {
    @Published private(set) var displays: [DisplayInfo] = []

    init() {
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        displays = NSScreen.screens.map(Self.info(for:))
    }

    /// The chosen display, or automatic: the first external display, else the main one.
    func targetScreen(preferred id: CGDirectDisplayID) -> NSScreen? {
        let screens = NSScreen.screens
        if id != 0, let screen = screens.first(where: { $0.displayID == id }) { return screen }
        return screens.first { CGDisplayIsBuiltin($0.displayID) == 0 } ?? NSScreen.main ?? screens.first
    }

    static func info(for screen: NSScreen) -> DisplayInfo {
        let id = screen.displayID
        let mode = CGDisplayCopyDisplayMode(id)
        let scale = screen.backingScaleFactor
        var refresh = mode?.refreshRate ?? 0
        if refresh <= 0 { refresh = Double(screen.maximumFramesPerSecond) }
        return DisplayInfo(id: id,
                           name: screen.localizedName,
                           pixelWidth: mode?.pixelWidth ?? Int(screen.frame.width * scale),
                           pixelHeight: mode?.pixelHeight ?? Int(screen.frame.height * scale),
                           refreshRate: refresh,
                           isBuiltIn: CGDisplayIsBuiltin(id) != 0)
    }
}

// MARK: - Video window

/// Layer-hosting view whose backing layer is the CAMetalLayer the renderer draws into.
final class VideoView: NSView {
    let metalLayer = CAMetalLayer()

    init(device: MTLDevice) {
        super.init(frame: .zero)
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 2
        metalLayer.displaySyncEnabled = true
        metalLayer.presentsWithTransaction = false
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        layer = metalLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    /// Drawable = the view's size in native pixels, so nothing is rescaled before the compositor.
    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
    }
}

final class VideoWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Borderless window covering one whole display, or an ordinary 16:9 window, with the SwiftUI overlay stacked above the video.
final class VideoWindowController {
    let window: VideoWindow
    let videoView: VideoView
    private let overlayView: NSView

    init<Overlay: View>(device: MTLDevice, overlay: Overlay) {
        videoView = VideoView(device: device)
        let hosting = NSHostingView(rootView: overlay)
        hosting.sizingOptions = []
        overlayView = hosting

        let initialFrame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        let container = NSView(frame: initialFrame)
        for view in [videoView, overlayView] {
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }

        window = VideoWindow(contentRect: initialFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = container
        window.title = "Clarion"
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone]
        window.acceptsMouseMovedEvents = true
    }

    /// The name the ordinary window's place and size are remembered under.
    private static let frameName = "ClarionWindow"
    private(set) var isWindowed = false
    /// Off while recording: a video file has one picture size.
    var canResize = true { didSet { applyResizable() } }

    /// Hidden overlay = nothing composited on top of the video.
    var overlayVisible: Bool {
        get { !overlayView.isHidden }
        set { if overlayView.isHidden == newValue { overlayView.isHidden = !newValue } }
    }

    func show(on screen: NSScreen, windowed: Bool) {
        if windowed {
            // Only on the way in: after that the window stays where the user puts it.
            if !isWindowed { enterWindow(on: screen) }
        } else {
            if isWindowed { leaveWindow() }
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            if window.frame != screen.frame {
                window.setFrame(screen.frame, display: true)
            }
        }
        isWindowed = windowed
        videoView.updateDrawableSize()
        if !window.isVisible || !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        if !windowed { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    private func applyResizable() {
        guard isWindowed else { return }
        if canResize { window.styleMask.insert(.resizable) } else { window.styleMask.remove(.resizable) }
    }

    private func enterWindow(on screen: NSScreen) {
        NSApp.presentationOptions = []
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.hasShadow = true
        // The console's shape, so there are no black bars.
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.contentMinSize = NSSize(width: 800, height: 450)
        if !window.setFrameUsingName(Self.frameName) {
            // First time: most of the screen, at its left edge, so the rest is free for something else.
            let space = screen.visibleFrame
            let bar = window.frameRect(forContentRect: .zero).height
            let width = min(space.width * 0.9, (space.height * 0.9 - bar) * 16 / 9).rounded()
            let height = (width * 9 / 16).rounded() + bar
            window.setFrame(NSRect(x: space.minX, y: space.maxY - height, width: width, height: height), display: true)
        }
        // From here on macOS saves every move and resize.
        window.setFrameAutosaveName(Self.frameName)
    }

    private func leaveWindow() {
        // Before the frame changes, or the full screen's would be saved as the window's.
        window.setFrameAutosaveName("")
        // The window can't be miniaturized once it has no title bar.
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.contentResizeIncrements = NSSize(width: 1, height: 1) // lifts the 16:9 rule
        window.contentMinSize = .zero
        window.styleMask = [.borderless]
        window.hasShadow = false
    }
}
