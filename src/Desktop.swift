#if os(macOS)
import AppKit
import ImageIO

/// A stdio MCP server (`bit-desktop`) the agents use to see and drive this Mac.
enum Desktop {
    nonisolated(unsafe) static var scale = 1.0

    static let tools: [[String: Any]] = [
        tool("screenshot", "Capture the main display. Coordinates for the other tools are in this image's pixels.", [:]),
        tool("click", "Click at a point.", ["x": num, "y": num, "button": ["type": "string", "enum": ["left", "right"]], "double": ["type": "boolean"]], ["x", "y"]),
        tool("type", "Type text into the focused app.", ["text": ["type": "string"]], ["text"]),
        tool("key", "Press a key combo such as cmd+c, return, escape, cmd+shift+tab, left.", ["keys": ["type": "string"]], ["keys"]),
        tool("scroll", "Scroll at a point; positive dy scrolls down.", ["x": num, "y": num, "dy": num], ["x", "y", "dy"]),
    ]

    static let num: [String: Any] = ["type": "number"]

    static func tool(_ name: String, _ about: String, _ props: [String: Any], _ required: [String] = []) -> [String: Any] {
        ["name": name, "description": about, "inputSchema": ["type": "object", "properties": props, "required": required]]
    }

    static func run() async {
        while let line = readLine() {
            guard let req = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = req["id"] else { continue }
            let params = req["params"] as? [String: Any] ?? [:]
            var result: [String: Any] = [:]
            switch req["method"] as? String {
            case "initialize":
                result = ["protocolVersion": params["protocolVersion"] ?? "2025-06-18", "capabilities": ["tools": [:]], "serverInfo": ["name": "desktop", "version": "1"]]
            case "tools/list":
                result = ["tools": tools]
            case "tools/call":
                do {
                    result = ["content": try await call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:])]
                } catch {
                    result = ["content": [["type": "text", "text": "\(error.localizedDescription)"]], "isError": true]
                }
            default: break
            }
            let out = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
            FileHandle.standardOutput.write(out + Data([10]))
        }
    }

    static func call(_ name: String, _ a: [String: Any]) async throws -> [[String: Any]] {
        func n(_ k: String) -> Double { (a[k] as? NSNumber)?.doubleValue ?? 0 }
        let point = CGPoint(x: n("x") / scale, y: n("y") / scale)
        switch name {
        case "screenshot":
            guard CGPreflightScreenCaptureAccess() else { throw Failure("Bit needs Screen Recording access in System Settings › Privacy & Security.") }
            // The system's screencapture, not ScreenCaptureKit: that would check this helper in as a second Bit app,
            // which shows in the Dock and stops `open` from launching the real one.
            let file = FileManager.default.temporaryDirectory.appending(path: "bit-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: file) }
            let p = Process()
            p.executableURL = URL(filePath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-C", "-m", "-t", "png", file.path]
            try p.run()
            p.waitUntilExit()
            let bounds = CGDisplayBounds(CGMainDisplayID())
            scale = min(1, 1456 / bounds.width)
            let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: max(width, height)] as CFDictionary)
            else { throw Failure("Couldn't take a screenshot") }
            let jpeg = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { throw Failure("Couldn't encode the screenshot") }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            CGImageDestinationFinalize(dest)
            return [["type": "image", "data": (jpeg as Data).base64EncodedString(), "mimeType": "image/jpeg"], ["type": "text", "text": "\(image.width)x\(image.height)"]]
        case "click":
            try access()
            let right = a["button"] as? String == "right"
            let (down, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            for i in 1...(a["double"] as? Bool == true ? 2 : 1) {
                for type in [down, up] {
                    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left)
                    e?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                    e?.post(tap: .cghidEventTap)
                }
            }
        case "type":
            try access()
            let text = Array((a["text"] as? String ?? "").utf16)
            for chunk in stride(from: 0, to: text.count, by: 16).map({ Array(text[$0..<min($0 + 16, text.count)]) }) {
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    e?.post(tap: .cghidEventTap)
                }
                try await Task.sleep(for: .milliseconds(8))
            }
        case "key":
            try access()
            var flags: CGEventFlags = [], code: CGKeyCode?
            for part in (a["keys"] as? String ?? "").lowercased().split(separator: "+").map(String.init) {
                switch part {
                case "cmd", "command": flags.insert(.maskCommand)
                case "shift": flags.insert(.maskShift)
                case "alt", "option", "opt": flags.insert(.maskAlternate)
                case "ctrl", "control": flags.insert(.maskControl)
                default: code = keys[part]
                }
            }
            guard let code else { throw Failure("Unknown key") }
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                e?.flags = flags
                e?.post(tap: .cghidEventTap)
            }
        case "scroll":
            try access()
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-n("dy")), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        default:
            throw Failure("Unknown tool")
        }
        try await Task.sleep(for: .milliseconds(150))
        return [["type": "text", "text": "ok"]]
    }

    static func access() throws {
        guard CGPreflightPostEventAccess() else { throw Failure("Bit needs Accessibility access in System Settings › Privacy & Security.") }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    static let keys: [String: CGKeyCode] = {
        var k: [String: CGKeyCode] = ["return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117]
        let chars: [(String, CGKeyCode)] = [("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9), ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("=", 24), ("9", 25), ("7", 26), ("-", 27), ("8", 28), ("0", 29), ("]", 30), ("o", 31), ("u", 32), ("[", 33), ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("'", 39), ("k", 40), (";", 41), ("\\", 42), (",", 43), ("/", 44), ("n", 45), ("m", 46), (".", 47), ("`", 50)]
        for (c, v) in chars { k[c] = v }
        for (i, v) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { k["f\(i + 1)"] = CGKeyCode(v) }
        return k
    }()
}
#endif
