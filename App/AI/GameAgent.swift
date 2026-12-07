import UIKit

/// The Chat agent's eyes and hands in a running LÖVE game: screenshots and input (keys, taps,
/// drags, a gamepad). Commands go to the game through the runtime's debugger channel, marked
/// "agent:" (Runtimes/common/DebugChannel.mm), as Lua tables, whether or not it's being debugged;
/// duocode_hooks.lua does them once a frame and answers each when it's done, with JSON starting
/// {"agent": (RuntimeHost hands those here instead of to the debugger).
final class GameAgent {
    static let shared = GameAgent()

    /// Set by IDEViewController: sends a command to the running game, and whether a game (not a
    /// console program) is running.
    var send: ((String) -> Void)?
    var gameRunning: (() -> Bool)?

    private var pending: [Int: (reply: ([String: Any]) -> Void, timeout: DispatchWorkItem)] = [:]
    private var nextID = 1

    /// The commands the agent may send, with the arguments each takes (anything else is dropped).
    static let ops: [String: Set<String>] = [
        "key": ["key", "action", "seconds"],
        "text": ["text"],
        "pointer": ["x", "y", "action", "seconds"],
        "drag": ["x", "y", "toX", "toY", "seconds"],
        "gamepad": ["button", "action", "seconds"],
        "stick": ["stick", "x", "y", "seconds"],
        "wait": ["seconds"],
        "release": [],
    ]

    /// Input: `command` is { op, ...its arguments }. Answers { ok } or { error } once the game has
    /// done it (a key held for a second, after that second).
    func input(_ command: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        guard let op = command["op"] as? String, let allowed = Self.ops[op] else {
            return completion(["error": "There's no game input called \(command["op"] ?? "nothing")."])
        }
        var args: [String: Any] = [:]
        for (key, value) in command where allowed.contains(key) { args[key] = value }
        // Long holds wait as long as they last, and a little more.
        let seconds = (args["seconds"] as? Double) ?? (args["seconds"] as? Int).map(Double.init) ?? 0.5
        run(op, args, timeout: min(60, max(0, seconds)) + 5, completion: completion)
    }

    /// Input from the on-screen controller (GameControllerView): sent straight away with no answer
    /// waited for (id 0, which handle() drops), so a held button costs nothing while it's held.
    func control(_ command: [String: Any]) {
        guard gameRunning?() == true, let send, let op = command["op"] as? String, let allowed = Self.ops[op] else { return }
        var args: [String: Any] = ["id": 0, "op": op]
        for (key, value) in command where allowed.contains(key) { args[key] = value }
        send("agent:" + Self.lua(args))
    }

    /// A screenshot of the game: { image (JPEG, base64, at most `maxSide` pixels a side), width,
    /// height (the game's own coordinates, which input uses) } or { error }.
    func look(maxSide: CGFloat = 1024, completion: @escaping ([String: Any]) -> Void) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-look-\(UUID().uuidString).png")
        run("look", ["path": file.path], timeout: 8) { reply in
            defer { try? FileManager.default.removeItem(at: file) }
            if let error = reply["error"] { return completion(["error": error]) }
            guard let image = UIImage(contentsOfFile: file.path), let jpeg = Self.scaled(image, maxSide: maxSide) else {
                return completion(["error": "The screenshot couldn't be read."])
            }
            completion(["image": jpeg.base64EncodedString(), "mime": "image/jpeg",
                        "width": reply["width"] ?? 0, "height": reply["height"] ?? 0])
        }
    }

    private func run(_ op: String, _ args: [String: Any], timeout: Double, completion: @escaping ([String: Any]) -> Void) {
        guard gameRunning?() == true, let send else {
            return completion(["error": "No game is running. Start it with run_program and keep_running true."])
        }
        let id = nextID
        nextID += 1
        var command = args
        command["id"] = id
        command["op"] = op
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pending.removeValue(forKey: id) != nil else { return }
            completion(["error": "The game didn't answer (it may be paused, or not drawing)."])
        }
        pending[id] = (completion, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        send("agent:" + Self.lua(command))
    }

    /// A reply from the game (RuntimeHost's debug events): true when it was the agent's.
    func handle(_ json: String) -> Bool {
        guard json.hasPrefix("{\"agent\":") else { return false }
        guard let data = json.data(using: .utf8), let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = reply["id"] as? Int, let request = pending.removeValue(forKey: id) else { return true }
        request.timeout.cancel()
        if reply["ok"] as? Bool == true {
            request.reply(reply)
        } else {
            request.reply(["error": reply["error"] as? String ?? "The game couldn't do it."])
        }
        return true
    }

    /// The game stopped: whatever was waiting is told.
    func gameEnded() {
        let waiting = pending
        pending = [:]
        for (_, request) in waiting {
            request.timeout.cancel()
            request.reply(["error": "The game stopped."])
        }
    }

    // MARK: - Lua

    /// A value as a Lua literal: strings quoted with every special character escaped, so a
    /// command is only ever data (the game loads it with no globals, too).
    static func lua(_ value: Any) -> String {
        switch value {
        case let s as String:
            var out = "\""
            for unit in s.utf8 {
                switch unit {
                case UInt8(ascii: "\""): out += "\\\""
                case UInt8(ascii: "\\"): out += "\\\\"
                case 0x20...0x7E: out += String(UnicodeScalar(unit))
                // \ddd, three digits so a digit after it isn't read as part of it: newlines,
                // control characters and UTF-8's bytes.
                default: out += String(format: "\\%03d", Int(unit))
                }
            }
            return out + "\""
        case let n as NSNumber:
            // JSON's true and false are NSNumbers too, but CFBooleans; `as Bool` would also take 0 and 1.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            let d = n.doubleValue
            return d.isFinite ? (d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)) : "0"
        case let d as [String: Any]:
            let fields = d.keys.sorted().compactMap { key -> String? in
                guard key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else { return nil }
                return "\(key) = \(lua(d[key]!))"
            }
            return "{ " + fields.joined(separator: ", ") + " }"
        case let a as [Any]:
            return "{ " + a.map { lua($0) }.joined(separator: ", ") + " }"
        default:
            return "nil"
        }
    }

    /// A JPEG of `image` at most `maxSide` pixels a side.
    private static func scaled(_ image: UIImage, maxSide: CGFloat) -> Data? {
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let factor = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let scaled = UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        return scaled.jpegData(compressionQuality: 0.8)
    }
}
