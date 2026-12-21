//
//  TerminalWindowGeometry.swift
//  Runner
//
//  Where the AFK Terminal window goes: the sizes each window mode uses and the
//  rule for deciding whether a remembered frame can still be shown.
//  Pure geometry — it reads no window and touches no defaults — so the window
//  owns policy and this stays something you can reason about on its own.
//

import AppKit

enum TerminalWindowGeometry {
    /// Compact fixed panel used for onboarding and pairing, before there is a
    /// workspace to size.
    static let compactSize = NSSize(width: 560, height: 400)

    /// Terminal size used the first time Terminal opens on a machine.
    static let defaultTerminalSize = NSSize(width: 960, height: 600)

    /// Smallest terminal that still leaves room for a usable TUI.
    static let minimumTerminalSize = NSSize(width: 480, height: 320)

    /// Defaults key holding the terminal frame between openings. Settings is a
    /// fixed panel with no geometry worth keeping, so only terminal mode reads
    /// or writes it.
    static let terminalFrameKey = "AFKTerminalWindowFrame"

    /// The remembered terminal frame, if it can still be shown.
    ///
    /// `stored` is the `NSStringFromRect` form written at the last move or
    /// resize; `visibleScreenFrames` are the current screens' visible frames.
    ///
    /// The check that matters is whether the frame still lands on an attached
    /// display: one saved on a monitor that has since been unplugged would put
    /// the window where the user cannot reach it, so it is rejected and the
    /// caller falls back to a centered default. Frames that merely hang off an
    /// edge are kept — `NSWindow.setFrame(_:display:)` constrains those back
    /// onto the screen itself.
    ///
    /// A frame smaller than the minimum is grown rather than rejected; the
    /// position is still the one the user chose.
    static func usableTerminalFrame(
        stored: String?,
        visibleScreenFrames: [NSRect]
    ) -> NSRect? {
        guard let stored else { return nil }

        var frame = NSRectFromString(stored)
        // NSRectFromString yields a zero rect for anything unparseable.
        guard frame.width > 0, frame.height > 0 else { return nil }

        frame.size.width = max(frame.width, minimumTerminalSize.width)
        frame.size.height = max(frame.height, minimumTerminalSize.height)

        let reachable = visibleScreenFrames.contains { $0.intersects(frame) }
        return reachable ? frame : nil
    }
}
