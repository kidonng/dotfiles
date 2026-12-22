import AppKit
import SafariServices
import os.log

class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = request?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]

        let payload = handle(message)
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: payload]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func handle(_ message: [String: Any]) -> [String: Any] {
        switch message["command"] as? String ?? "" {
        case "Clipboard.write":
            guard let text = message["text"] as? String else {
                return ["error": "missing text"]
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string) ? [:] : ["error": "failed to write clipboard"]

        case "Clipboard.read":
            return ["data": NSPasteboard.general.string(forType: .string) ?? ""]

        case "Settings.read":
            let path = (NSHomeDirectory() as NSString).appendingPathComponent(".surfingkeys.js")
            do {
                let data = try String(contentsOfFile: path, encoding: .utf8)
                return ["data": data]
            } catch {
                return ["error": error.localizedDescription]
            }

        default:
            return ["error": "unsupported native command: \(message["command"] ?? "")"]
        }
    }
}
