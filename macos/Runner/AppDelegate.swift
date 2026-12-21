//
//  AppDelegate.swift
//  Runner
//
//  App delegate for Flutter Host menu bar app.
//  Menu bar setup is handled in MainFlutterWindow.
//

import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
    override func applicationDidFinishLaunching(_ notification: Notification) {
        // macOS press-and-hold (the accent picker) suppresses key auto-repeat,
        // and the terminal receives printable keys through the text-input
        // context where that policy applies — so held keys would never repeat.
        // Registering (not setting) keeps the override process-local and lets
        // an explicit per-app user default win.
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        super.applicationDidFinishLaunching(notification)
    }

    override func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        // Don't quit when window closes - we're a menu bar app
        false
    }

    override func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool {
        true
    }

    /// Quit is a graceful shutdown: Dart closes terminal sessions, media, and
    /// sockets before the process exits.
    ///
    /// Deliberately does not call super. This override owns the reply, while
    /// Flutter's own implementation answers for the engine's exit-request
    /// channel, which the host does not use.
    override func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        AppState.shared.beginTermination()
    }
}
