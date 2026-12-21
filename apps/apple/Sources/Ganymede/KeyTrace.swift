#if DEBUG && os(iOS)
import Foundation
import ObjectiveC
import UIKit
import WebKit

/// UI tests only (`-UITesting --uitest-key-log`): writes every hardware key
/// press the app gets, with its modifiers and the first responder, and every
/// keydown the page gets, to `<uitest root>/key-log.txt`, so a CI run shows
/// where a key went (#1217, #1347).
@MainActor
enum KeyTrace {
    static var enabled: Bool {
        UITestHarness.isActive && ProcessInfo.processInfo.arguments.contains("--uitest-key-log")
    }

    private static var file: URL? {
        UITestHarness.active?.root.appendingPathComponent("key-log.txt")
    }

    private static var installed = false

    static func install() {
        guard enabled, !installed else { return }
        installed = true
        let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:)))
        let traced = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.keyTraceSendEvent(_:)))
        if let original, let traced { method_exchangeImplementations(original, traced) }
        log("trace installed")
    }

    static func log(_ line: String) {
        guard let file else { return }
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970)
        let data = Data("\(stamp) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    static func describe(_ event: UIPressesEvent) -> String {
        let presses = event.allPresses.map { press -> String in
            var phase = "other"
            switch press.phase {
            case .began: phase = "down"
            case .ended: phase = "up"
            case .cancelled: phase = "cancel"
            case .changed: phase = "changed"
            case .stationary: phase = "stationary"
            @unknown default: break
            }
            guard let key = press.key else { return "\(phase) <no key>" }
            return "\(phase) chars=\(key.characters.debugDescription) bare=\(key.charactersIgnoringModifiers.debugDescription) mods=\(modifiers(key.modifierFlags)) code=\(key.keyCode.rawValue)"
        }
        let responder = UIResponder.keyTraceCurrent().map { String(describing: type(of: $0)) } ?? "nil"
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return "press [\(presses.joined(separator: "; "))] fr=\(responder) keyWindow=\(window.map { String(describing: type(of: $0)) } ?? "nil")"
    }

    static func modifiers(_ flags: UIKeyModifierFlags) -> String {
        var parts: [String] = []
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.alternate) { parts.append("alt") }
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.alphaShift) { parts.append("caps") }
        return parts.isEmpty ? "-" : parts.joined(separator: "+")
    }

    /// The page's side: every keydown, with what had focus and the notebook's mode.
    static var pageScript: WKUserScript? {
        guard enabled else { return nil }
        let source = """
        (function () {
          function post(kind, e) {
            try {
              var a = document.activeElement;
              var nb = document.querySelector('.jp-Notebook');
              var mode = nb ? (nb.classList.contains('jp-mod-commandMode') ? 'command' : (nb.classList.contains('jp-mod-editMode') ? 'edit' : '?')) : 'none';
              var desc = a ? (a.tagName + (a.id ? '#' + a.id : '') + '.' + String(a.className || '').split(' ').slice(0, 3).join('.')) : 'null';
              window.webkit.messageHandlers.uitestKeyLog.postMessage(
                kind + ' key=' + JSON.stringify(e.key) + ' code=' + e.code + ' meta=' + e.metaKey + ' alt=' + e.altKey +
                ' ctrl=' + e.ctrlKey + ' shift=' + e.shiftKey + ' trusted=' + e.isTrusted + ' active=' + desc + ' mode=' + mode +
                ' prevented=' + e.defaultPrevented);
            } catch (err) {}
          }
          window.addEventListener('keydown', function (e) { post('page-keydown', e); }, true);
          window.addEventListener('keydown', function (e) { post('page-keydown-after', e); }, false);
          window.addEventListener('focusin', function (e) {
            try {
              var t = e.target;
              window.webkit.messageHandlers.uitestKeyLog.postMessage('page-focusin ' + t.tagName + '.' + String(t.className || '').split(' ').slice(0, 3).join('.'));
            } catch (err) {}
          }, true);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    final class PageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let body = message.body as? String ?? "\(message.body)"
            let responder = UIResponder.keyTraceCurrent().map { String(describing: type(of: $0)) } ?? "nil"
            KeyTrace.log("\(body) fr=\(responder)")
        }
    }
}

extension UIApplication {
    @objc func keyTraceSendEvent(_ event: UIEvent) {
        if let presses = event as? UIPressesEvent {
            MainActor.assumeIsolated { KeyTrace.log(KeyTrace.describe(presses)) }
        }
        // Swapped: this calls the original `sendEvent(_:)`.
        keyTraceSendEvent(event)
    }
}

extension UIResponder {
    private static weak var keyTraceFound: UIResponder?

    static func keyTraceCurrent() -> UIResponder? {
        keyTraceFound = nil
        UIApplication.shared.sendAction(#selector(keyTraceCapture), to: nil, from: nil, for: nil)
        return keyTraceFound
    }

    @objc private func keyTraceCapture() {
        UIResponder.keyTraceFound = self
    }
}
#endif
