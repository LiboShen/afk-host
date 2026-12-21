//
//  AppState.swift
//  Runner
//
//  Holds the app state displayed by the native menu bar UI.
//  Updated by Flutter services via AppHostPlugin method channel.
//

import Combine
import FlutterMacOS
import Foundation

/// Observable app state for native SwiftUI menu bar view.
/// Flutter services update this state via method channel calls.
class AppState: ObservableObject {
    static let shared = AppState()

    // MARK: - Published Properties

    @Published var isConnectedToServer = false
    @Published var isStreaming = false
    @Published var connectedClientCount = 0
    @Published var pairedDeviceCount = 0
    @Published var pairedDeviceNames: [String] = []
    @Published var statusMessage = "Initializing..."
    @Published var errorMessage: String?

    /// Terminal sessions the host currently owns. Display state only — Dart
    /// answers the close and quit questions from its own manager, so a stale
    /// count here can never cost anyone a session.
    @Published var terminalSessionCount = 0

    // MARK: - Flutter Communication

    weak var flutterViewController: FlutterViewController?
    private var methodChannel: FlutterMethodChannel?

    private init() {}

    func setupMethodChannel(with messenger: FlutterBinaryMessenger) {
        methodChannel = FlutterMethodChannel(
            name: "app.afkdev.app_host",
            binaryMessenger: messenger
        )

        methodChannel?.setMethodCallHandler { [weak self] call, result in
            self?.handleMethodCall(call, result: result)
        }
    }

    // MARK: - Method Call Handler

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "updateState":
            handleUpdateState(call.arguments, result: result)

        case "updateTerminalSessionCount":
            handleUpdateTerminalSessionCount(call.arguments, result: result)

        case "showWindowForPrompt":
            withMainWindow { $0.showForPrompt() }
            result(nil)

        case "restoreWindowAfterPrompt":
            withMainWindow { $0.restoreAfterPrompt() }
            result(nil)

        case "notifyPairingComplete":
            handlePairingComplete(call.arguments, result: result)

        case "showMainWindow":
            showMainWindow()
            result(nil)

        case "hideMainWindow":
            hideMainWindow()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Window Control

    private func withMainWindow(_ body: @escaping (MainFlutterWindow) -> Void) {
        DispatchQueue.main.async {
            if let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) as? MainFlutterWindow {
                body(window)
            }
        }
    }

    private func showMainWindow() {
        withMainWindow { $0.showWindow() }
    }

    private func hideMainWindow() {
        withMainWindow { $0.hideWindow() }
    }

    private func handleUpdateState(_ arguments: Any?, result: FlutterResult) {
        guard let args = arguments as? [String: Any] else {
            result(FlutterError(code: "INVALID_ARGS", message: "Expected dictionary", details: nil))
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            if let isConnected = args["isConnectedToServer"] as? Bool {
                isConnectedToServer = isConnected
            }
            if let streaming = args["isStreaming"] as? Bool {
                isStreaming = streaming
            }
            if let clientCount = args["connectedClientCount"] as? Int {
                connectedClientCount = clientCount
            }
            if let pairedCount = args["pairedDeviceCount"] as? Int {
                pairedDeviceCount = pairedCount
            }
            if let names = args["pairedDeviceNames"] as? [String] {
                pairedDeviceNames = names
            }
            if let status = args["statusMessage"] as? String {
                statusMessage = status
            }
            if let error = args["errorMessage"] as? String {
                errorMessage = error.isEmpty ? nil : error
            } else {
                errorMessage = nil
            }
        }

        result(nil)
    }

    private func handleUpdateTerminalSessionCount(_ arguments: Any?, result: FlutterResult) {
        guard let args = arguments as? [String: Any], let count = args["count"] as? Int else {
            result(FlutterError(code: "INVALID_ARGS", message: "Expected count", details: nil))
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.terminalSessionCount = count
        }

        result(nil)
    }

    private func handlePairingComplete(_ arguments: Any?, result: FlutterResult) {
        guard arguments is [String: Any] else {
            result(FlutterError(code: "INVALID_ARGS", message: "Expected dictionary", details: nil))
            return
        }
        result(nil)
    }

    // MARK: - Actions (Native -> Flutter)

    /// Every menu bar route opens the same workspace window; only the
    /// destination inside it differs. Pairing lives in Settings › General, so
    /// it opens Settings rather than a panel of its own. Onboarding is the one
    /// exception, and it arrives through `showMainWindow` without a mode.
    func showPairingWindow() {
        methodChannel?.invokeMethod("showPairing", arguments: nil)
        showWorkspaceWindow()
    }

    func showSettingsWindow() {
        methodChannel?.invokeMethod("showSettings", arguments: nil)
        showWorkspaceWindow()
    }

    func showTerminalWindow() {
        methodChannel?.invokeMethod("showTerminal", arguments: nil)
        showWorkspaceWindow()
    }

    private func showWorkspaceWindow() {
        if let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) as? MainFlutterWindow {
            window.setWorkspaceMode(true)
            window.showWindow()
        } else if let window = NSApp.windows.first {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func requestQuit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Lifecycle Questions

    /// Ask Dart whether the window may hide. Closing detaches a viewer and
    /// leaves sessions running, which the first close explains before doing.
    ///
    /// Anything other than an explicit `false` hides the window, so a host
    /// that cannot answer behaves the way it did before there were prompts.
    func confirmWindowClose(_ completion: @escaping (Bool) -> Void) {
        guard let methodChannel else {
            completion(true)
            return
        }
        methodChannel.invokeMethod("confirmWindowClose", arguments: nil) { reply in
            completion(reply as? Bool ?? true)
        }
    }

    // MARK: - Termination

    /// Whether a quit is already being asked about or carried out.
    private var isTerminating = false

    /// Give Dart ownership of graceful shutdown and let the process exit once
    /// it has closed sessions, media, and sockets.
    ///
    /// Every route to quitting funnels here through
    /// `applicationShouldTerminate` — the status item, the Dock, and the ⌘Q
    /// app menu that is on screen whenever the window is open.
    ///
    /// Quit is the one action that ends every terminal session, so Dart is
    /// asked first and nothing is torn down until the user has confirmed.
    func beginTermination() -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        guard let methodChannel else { return .terminateNow }
        isTerminating = true

        methodChannel.invokeMethod("confirmQuit", arguments: nil) { [weak self] reply in
            if let confirmed = reply as? Bool, !confirmed {
                // Cancelled: nothing has been shut down, and a later Quit must
                // be able to ask again.
                self?.isTerminating = false
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            self?.shutdownGracefully(over: methodChannel)
        }

        return .terminateLater
    }

    /// Deliberately timed from here rather than from the start of Quit: the
    /// deadline is on Dart's teardown, not on the user's decision.
    private func shutdownGracefully(over methodChannel: FlutterMethodChannel) {
        // Keep a timeout so a broken platform channel can never make Quit hang
        // indefinitely.
        let fallback = DispatchWorkItem {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: fallback)

        methodChannel.invokeMethod("quit", arguments: nil) { _ in
            fallback.cancel()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}
