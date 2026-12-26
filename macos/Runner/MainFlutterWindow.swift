//
//  MainFlutterWindow.swift
//  Runner
//
//  Main Flutter window that hosts the FlutterViewController.
//  Sets up the menu bar UI and manages window visibility.
//  In menu bar mode, this window is hidden by default and shown on demand.
//

import Cocoa
import FlutterMacOS
import SwiftUI

class MainFlutterWindow: NSWindow, NSWindowDelegate {
    // Menu bar components (static so they persist)
    private static var statusItem: NSStatusItem?
    private static var popover: NSPopover?
    private static var eventMonitor: Any?

    private var isWorkspaceMode = false

    /// True between the will/did pair of a full-screen transition, when the
    /// window reports intermediate frames that must not be remembered.
    private var isChangingFullScreen = false

    /// Set when hiding was requested while full-screen; the hide completes
    /// once AppKit has returned the window to its own space.
    private var hidesAfterFullScreenExit = false

    /// True while Dart is being asked about a close, so a second click on the
    /// red button cannot stack a second prompt.
    private var isAskingAboutClose = false

    /// How to put the window back if the prompt it was raised for is
    /// cancelled. A prompt is never allowed to leave the window somewhere the
    /// user did not put it.
    private enum PromptRestore {
        case none
        case hide
        case miniaturize
    }

    private var promptRestore: PromptRestore = .none

    private var isFullScreen: Bool { styleMask.contains(.fullScreen) }

    override func awakeFromNib() {
        let flutterViewController = FlutterViewController()
        let windowFrame = frame
        contentViewController = flutterViewController
        setFrame(windowFrame, display: false)

        RegisterGeneratedPlugins(registry: flutterViewController)
        // A fast incoming offer can precede the delayed auto-install hooks.
        InstallPeerConnectionFactorySwizzle()
        InstallScreenCapturerSwizzle()

        // Register custom plugins
        ClipboardChannel.register(messenger: flutterViewController.engine.binaryMessenger)
        InputInjection.register(with: flutterViewController.registrar(forPlugin: "InputInjection"))
        WindowManager.register(with: flutterViewController.registrar(forPlugin: "WindowManager"))
        CursorMonitor.register(with: flutterViewController.registrar(forPlugin: "CursorMonitor"))
        DisplayWakePlugin.register(with: flutterViewController.registrar(forPlugin: "DisplayWakePlugin"))
        LaunchAtLoginPlugin.register(with: flutterViewController.registrar(forPlugin: "LaunchAtLoginPlugin"))
        PermissionsPlugin.register(with: flutterViewController.registrar(forPlugin: "PermissionsPlugin"))

        // Set up AppState method channel for native <-> Flutter communication
        AppState.shared.setupMethodChannel(with: flutterViewController.engine.binaryMessenger)
        AppState.shared.flutterViewController = flutterViewController

        // Configure window as a fixed-size panel with seamless title bar.
        // Miniaturization stays in the mask for both shapes: sending a window
        // to the Dock is standard behavior a mode switch should not remove.
        title = "AFK Host"
        styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        titleVisibility = .visible
        backgroundColor = NSColor(red: 0x1E / 255, green: 0x1E / 255, blue: 0x1E / 255, alpha: 1.0)
        isMovableByWindowBackground = true
        // Both modes draw dark content under a transparent titlebar. Without
        // an explicit dark appearance AppKit picks title and control colors
        // for the system theme, leaving near-black title text on that titlebar
        // whenever the Mac is in light mode.
        appearance = NSAppearance(named: .darkAqua)
        delegate = self

        // Start as the compact onboarding panel. The workspace widens the
        // window and makes it resizable via setWorkspaceMode().
        applyCompactGeometry()

        // Set up the menu bar
        setupMenuBar()

        super.awakeFromNib()

        // Window starts hidden (set in XIB), center it for when shown
        center()

        // Brief show/hide to properly initialize Flutter engine lifecycle
        DispatchQueue.main.async {
            self.orderFront(nil)
            self.orderOut(nil)
            // The main menu comes from the same nib, so it may not be in place
            // until this window has finished loading.
            self.connectPreferencesMenuItem()
        }
    }

    /// Point the app menu's `Preferences…` at Settings.
    ///
    /// The item ships from the Flutter template with a ⌘, key equivalent but
    /// no action, which leaves it visibly disabled now that the menu bar
    /// appears whenever the window is open. It is matched by key equivalent
    /// rather than title, which is localized.
    private func connectPreferencesMenuItem() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        guard let item = appMenu.items.first(where: {
            $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command
        }) else { return }
        item.target = self
        item.action = #selector(showPreferences)
    }

    @objc private func showPreferences() {
        AppState.shared.showSettingsWindow()
    }

    // MARK: - Menu Bar Setup

    private func setupMenuBar() {
        MainFlutterWindow.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = MainFlutterWindow.statusItem?.button {
            if let image = NSImage(named: "MenuBarIcon") {
                image.isTemplate = true
                button.image = image
            } else if let image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "AFK Host") {
                button.image = image
            } else {
                button.title = "AFK"
            }
            button.target = self
            button.action = #selector(togglePopover)
        }

        MainFlutterWindow.popover = NSPopover()
        MainFlutterWindow.popover?.contentSize = NSSize(width: 260, height: 220)
        MainFlutterWindow.popover?.behavior = .transient
        MainFlutterWindow.popover?.animates = true
        MainFlutterWindow.popover?.contentViewController = NSHostingController(rootView: MenuBarView())
    }

    @objc private func togglePopover() {
        if let popover = MainFlutterWindow.popover {
            if popover.isShown {
                closePopover()
            } else {
                showPopover()
            }
        }
    }

    private func showPopover() {
        if let button = MainFlutterWindow.statusItem?.button {
            MainFlutterWindow.popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

            MainFlutterWindow.eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
    }

    private func closePopover() {
        MainFlutterWindow.popover?.performClose(nil)

        if let monitor = MainFlutterWindow.eventMonitor {
            NSEvent.removeMonitor(monitor)
            MainFlutterWindow.eventMonitor = nil
        }
    }

    // MARK: - Window Visibility

    override func close() {
        hideWindow()
    }

    /// Show the shared window and let AFK behave like a normal app while it is
    /// on screen: Dock icon, ⌘-Tab, and the standard menu bar. The status item
    /// is present under either activation policy, so nothing is given up.
    func showWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if isMiniaturized {
            deminiaturize(nil)
        }
        // Come to the Space the user is on rather than dragging them back to
        // the one this window was last shown in. Hiding the window keeps its
        // Space assignment, so without this, opening the terminal from the
        // status item can switch desktops out from under the user. The saved
        // frame still applies — only which Space it lands in changes.
        //
        // The flag must not stay set: a window carrying it is skipped by the
        // focus restoration that runs on a Space switch, so the terminal
        // would lose key to another app every time the user switched away
        // and back. It also must not be removed before AppKit commits this
        // show to the window server — windowDidBecomeKey fires synchronously
        // inside makeKeyAndOrderFront, which is too early and cancels the
        // move. The next runloop turn is after the commit, so the move has
        // happened and the window is an ordinary resident of its new Space.
        //
        // A full-screen window owns a Space of its own and cannot move; macOS
        // switches to it, which is the only coherent answer there.
        collectionBehavior.insert(.moveToActiveSpace)
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            self.collectionBehavior.remove(.moveToActiveSpace)
        }
    }

    /// Bring the window up so Dart has somewhere to ask the user something.
    /// Quit reaches this from the status item, where there may be no window on
    /// screen — and the sessions at stake are exactly what the sidebar shows.
    func showForPrompt() {
        if isMiniaturized {
            promptRestore = .miniaturize
        } else if !isVisible {
            promptRestore = .hide
            // A window nobody has opened yet is still the compact onboarding
            // panel; the workspace is the shape that can show the sessions
            // being asked about.
            setWorkspaceMode(true)
        }
        showWindow()
    }

    /// Undo `showForPrompt` after a cancelled prompt.
    func restoreAfterPrompt() {
        let restore = promptRestore
        promptRestore = .none
        switch restore {
        case .none: break
        case .hide: hideWindow()
        case .miniaturize: miniaturize(nil)
        }
    }

    /// Hide the window and return AFK to a menu-bar-only accessory. This only
    /// detaches the viewer: terminal sessions, signaling, and the status item
    /// keep running.
    func hideWindow() {
        if isFullScreen {
            // Ordering a full-screen window out leaves its Space behind with
            // nothing in it. Drop back to a normal window first and finish
            // hiding from windowDidExitFullScreen.
            hidesAfterFullScreenExit = true
            toggleFullScreen(nil)
            return
        }
        orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: - Window Mode

    /// Toggle between the compact onboarding panel and the resizable
    /// workspace that holds the terminal and Settings.
    ///
    /// The workspace restores the frame the user last left it at, so an agent
    /// TUI keeps the space it was given. Settings is a destination inside that
    /// workspace, not a shape of its own — only onboarding, which runs before
    /// there is a workspace to speak of, still gets the fixed panel.
    func setWorkspaceMode(_ on: Bool) {
        // Capture the geometry being left *before* the mode flips, while
        // saveTerminalFrame's own guard still sees the workspace.
        if isWorkspaceMode, !on { saveTerminalFrame() }

        isWorkspaceMode = on
        title = on ? "AFK Terminal" : "AFK Host"

        // A full-screen window owns its frame and style mask, and AppKit
        // restores both on exit. Resizing it here would fight that, so a mode
        // switch while full-screen only relabels the window and lets the
        // Flutter view keep the space it already has.
        guard !isFullScreen, !isChangingFullScreen else { return }

        if on {
            applyWorkspaceGeometry()
        } else {
            applyCompactGeometry()
        }
    }

    private func applyWorkspaceGeometry() {
        styleMask.insert(.resizable)
        collectionBehavior.insert(.fullScreenPrimary)
        // Relax the limits before touching the frame: the compact panel pins
        // min == max, which would otherwise clamp the restored size back down.
        minSize = TerminalWindowGeometry.minimumTerminalSize
        maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        if let frame = savedTerminalFrame() {
            setFrame(frame, display: true)
        } else {
            setContentSize(TerminalWindowGeometry.defaultTerminalSize)
            center()
        }
    }

    private func applyCompactGeometry() {
        collectionBehavior.remove(.fullScreenPrimary)
        styleMask.remove(.resizable)
        // Size first, then pin: setting max before the resize would clamp the
        // panel to a frame the size of its intended content.
        setContentSize(TerminalWindowGeometry.compactSize)
        minSize = TerminalWindowGeometry.compactSize
        maxSize = TerminalWindowGeometry.compactSize
    }

    // MARK: - Terminal Geometry

    /// Remember where the user put the terminal. Recorded on every move and
    /// resize rather than only on the way out, so the frame also survives
    /// quitting or closing straight from the workspace.
    private func saveTerminalFrame() {
        guard isWorkspaceMode, !isFullScreen, !isChangingFullScreen, !isMiniaturized else {
            return
        }
        UserDefaults.standard.set(
            NSStringFromRect(frame),
            forKey: TerminalWindowGeometry.terminalFrameKey
        )
    }

    private func savedTerminalFrame() -> NSRect? {
        TerminalWindowGeometry.usableTerminalFrame(
            stored: UserDefaults.standard.string(forKey: TerminalWindowGeometry.terminalFrameKey),
            visibleScreenFrames: NSScreen.screens.map(\.visibleFrame)
        )
    }

    // MARK: - NSWindowDelegate

    /// Closing this window detaches a viewer; the terminal sessions behind it
    /// keep running. Dart owns that explanation, so the close is always
    /// deferred: this returns `false` and hides the window itself once the
    /// answer comes back.
    func windowShouldClose(_: NSWindow) -> Bool {
        if isAskingAboutClose { return false }
        isAskingAboutClose = true
        AppState.shared.confirmWindowClose { [weak self] shouldHide in
            guard let self else { return }
            isAskingAboutClose = false
            if shouldHide { hideWindow() }
        }
        return false
    }

    func windowDidResize(_: Notification) {
        saveTerminalFrame()
    }

    func windowDidMove(_: Notification) {
        saveTerminalFrame()
    }

    func windowWillEnterFullScreen(_: Notification) {
        isChangingFullScreen = true
    }

    func windowDidEnterFullScreen(_: Notification) {
        isChangingFullScreen = false
    }

    func windowWillExitFullScreen(_: Notification) {
        isChangingFullScreen = true
    }

    func windowDidExitFullScreen(_: Notification) {
        isChangingFullScreen = false
        saveTerminalFrame()

        // Switching to Settings while full-screen deliberately leaves the
        // window alone, so the compact panel is owed its geometry once the
        // window is its own size again.
        if !isWorkspaceMode {
            applyCompactGeometry()
        }

        if hidesAfterFullScreenExit {
            hidesAfterFullScreenExit = false
            hideWindow()
        }
    }
}
