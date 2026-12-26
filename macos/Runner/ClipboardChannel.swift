// Both Apple runners expose the same single-item Flutter bridge, independent of input.

#if os(iOS)
    import Flutter
#else
    import FlutterMacOS
#endif
import Foundation

enum ClipboardChannel {
    static func register(messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "app.afkdev/clipboard", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            Task { @MainActor in
                do {
                    switch call.method {
                    case "read":
                        switch try await ClipboardBoard.read() {
                        case let .text(text): result(["text": text])
                        case let .png(data, width, height):
                            result(["png": FlutterStandardTypedData(bytes: data), "width": width, "height": height])
                        }
                    case "validatePng", "write":
                        let write = call.method == "write"
                        let item = try await decode(call.arguments, allowText: write)
                        if write { try ClipboardBoard.write(item) }
                        result(nil)
                    default: result(FlutterMethodNotImplemented)
                    }
                } catch {
                    result(flutterError(error as? ClipboardFailure ?? .failed))
                }
            }
        }
    }

    private static func decode(_ arguments: Any?, allowText: Bool) async throws -> ClipboardItem {
        guard let args = arguments as? [String: Any] else { throw ClipboardFailure.failed }
        if allowText, args.count == 1, let text = args["text"] as? String {
            return try ClipboardItem.plainText(text)
        }
        guard args.count == 3, let bytes = args["png"] as? FlutterStandardTypedData, bytes.type == .uInt8,
              let width = args["width"] as? Int, let height = args["height"] as? Int
        else { throw ClipboardFailure.failed }
        let data = bytes.data
        return try await Task.detached(priority: .userInitiated) {
            try ClipboardItem.receivedPNG(data, width: width, height: height)
        }.value
    }

    private static func flutterError(_ error: ClipboardFailure) -> FlutterError {
        switch error {
        case .unreadable: FlutterError(code: "unreadable", message: nil, details: nil)
        case .privateItem, .unsupported:
            FlutterError(code: "unreadable", message: nil, details: [
                "reason": error == .privateItem ? "private" : "unsupported",
            ])
        case let .tooLarge(metric, actual, limit):
            FlutterError(code: "too_large", message: nil, details: [
                "metric": metric, "actual": actual, "limit": limit,
            ])
        case .failed: FlutterError(code: "failed", message: nil, details: nil)
        }
    }
}
