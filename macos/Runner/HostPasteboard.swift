// Takes one AppKit snapshot or publishes a fresh, host-only pasteboard item.

import AppKit

@MainActor
enum ClipboardBoard {
    static func read(from board: NSPasteboard = .general) async throws -> ClipboardItem {
        guard let items = board.pasteboardItems else { throw ClipboardFailure.unreadable }
        guard items.count == 1, let item = items.first else { throw ClipboardFailure.unsupported }
        let types = item.types
        let imageType = try ClipboardItem.imageType(in: types.map(\.rawValue))
        // Writers can label a file URL as a generic URL alongside a preview.
        if types.contains(.URL) {
            guard let string = item.string(forType: .URL) else { throw ClipboardFailure.unreadable }
            guard let url = URL(string: string), !url.isFileURL else { throw ClipboardFailure.unsupported }
        }
        if let imageType {
            guard let data = item.data(forType: .init(imageType)) else { throw ClipboardFailure.unreadable }
            return try await Task.detached(priority: .userInitiated) {
                try ClipboardItem.sourceImage(data)
            }.value
        }
        guard types.contains(.string) else { throw ClipboardFailure.unsupported }
        guard let data = item.data(forType: .string) else { throw ClipboardFailure.unreadable }
        return try ClipboardItem.utf8Text(data)
    }

    static func write(_ value: ClipboardItem, to board: NSPasteboard = .general) throws {
        let item = NSPasteboardItem()
        switch value {
        case let .text(text):
            guard item.setString(text, forType: .string) else { throw ClipboardFailure.failed }
        case let .png(data, _, _):
            guard item.setData(data, forType: .png) else { throw ClipboardFailure.failed }
        }
        board.prepareForNewContents(with: [.currentHostOnly])
        guard board.writeObjects([item]) else { throw ClipboardFailure.failed }
    }
}
