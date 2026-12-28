import SwiftUI

let adb = NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"
let tvAddress = "192.168.29.50:5555"
// aml_keypad, the device the real remote uses. sendevent, because `input keyevent` takes 1.5s per press here.
// ponytail: event number and scancodes are for this TV's firmware; re-read `getevent -p` after an update.
let keypad = "/dev/input/event0"

enum Key: Int {
    case power = 116, up = 103, down = 108, left = 105, right = 106, ok = 28
    case back = 158, home = 102, volumeUp = 115, volumeDown = 114, mute = 113
}

// The app runs its own adb server in the foreground, as a child. macOS only lets processes with Local Network
// permission reach the TV; a child shares the app's, but adb's usual detached server has none and gets
// "No route to host". A private port keeps the client from talking to (or auto-starting) that kind.
let serverPort: UInt16 = 5038
let adbEnvironment = ProcessInfo.processInfo.environment.merging(
    ["ANDROID_ADB_SERVER_PORT": String(serverPort)]) { _, new in new }

func runADB(_ args: String..., timeout: Double = 3) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: adb)
    process.arguments = args
    process.environment = adbEnvironment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return false }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

// One key typed on the Mac, as the TV should receive it.
enum Stroke {
    case key(Int, shift: Bool = false) // a scancode on `keypad`
    case input(String) // for keys the keypad's layout lacks; `input` takes 1.5s, so only those

    static let characters: [Character: Stroke] = {
        var map: [Character: Stroke] = [" ": .key(57)]
        // Each row's scancodes are consecutive. Backquote is 399 on this TV rather than the usual 41.
        for (first, plain, shifted) in [(2, "1234567890-=", "!@#$%^&*()_+"), (16, "qwertyuiop[]", "QWERTYUIOP{}"),
                                        (30, "asdfghjkl;'", "ASDFGHJKL:\""), (44, "zxcvbnm,./", "ZXCVBNM<>?"),
                                        (43, "\\", "|"), (399, "`", "~")] {
            for (offset, character) in plain.enumerated() { map[character] = .key(first + offset) }
            for (offset, character) in shifted.enumerated() { map[character] = .key(first + offset, shift: true) }
        }
        // The firmware's layout has Q commented out.
        map["q"] = .input("text q")
        map["Q"] = .input("text Q")
        return map
    }()

    static func from(_ event: NSEvent) -> [Stroke] {
        switch event.keyCode {
        case 36, 76: return [.input("keyevent 66")] // Enter submits; the keypad's own Enter is OK, which presses on-screen keys
        case 51: return [.key(14)] // backspace
        case 123: return [.key(Key.left.rawValue)]
        case 124: return [.key(Key.right.rawValue)]
        case 125: return [.key(Key.down.rawValue)]
        case 126: return [.key(Key.up.rawValue)]
        default: return (event.characters ?? "").compactMap { characters[$0] } // the TV can't take accents or emoji
        }
    }

    // One write of raw input_events per run of keys, because each `sendevent` takes 50ms and a letter needs four.
    static func command(for strokes: [Stroke]) -> String {
        var commands: [String] = []
        var events = "", keys = 0
        func add(_ type: Int, _ code: Int, _ value: Int) {
            // 8 bytes of time, which the kernel fills in, then type, code and value, little-endian
            let bytes = [0, 0, 0, 0, 0, 0, 0, 0, type, 0, code & 0xff, code >> 8, value, 0, 0, 0]
            events += bytes.map { String(format: "\\x%02x", $0) }.joined()
        }
        func flush() {
            if keys > 0 { commands.append("printf '\(events)' > \(keypad)") }
            events = ""
            keys = 0
        }
        for stroke in strokes {
            switch stroke {
            case .key(let code, let shift):
                let codes = shift ? [42, code] : [code]
                for code in codes { add(1, code, 1); add(0, 0, 0) }
                for code in codes.reversed() { add(1, code, 0); add(0, 0, 0) }
                keys += 1
                if keys == 8 { flush() } // the kernel buffers 64 events and drops the rest; a shifted key is 8
            case .input(let arguments):
                flush()
                commands.append("input \(arguments)")
            }
        }
        flush()
        return commands.joined(separator: " && ")
    }
}

final class TV: ObservableObject {
    @Published var unreachable = false
    // While on, keys typed with the remote open go to the TV instead of the Mac.
    @Published var typing = false {
        didSet {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = typing ? NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] in self?.type($0) ?? $0 } : nil
        }
    }
    private var monitor: Any?
    private var typed: [Stroke] = [] // guarded by `typedLock`; typed but not yet sent
    private let typedLock = NSLock()
    private let queue = DispatchQueue(label: "tv") // one at a time, so presses land in order
    private var server: Process?
    private var waiting: Set<Key> = [] // main thread only; presses queued but not yet sent

    init() {
        queue.async {
            self.ensureServer()
            _ = runADB("connect", tvAddress)
        }
    }

    // A held arrow or volume button repeats faster than adb can keep up, so a key already waiting in the queue isn't queued again.
    // Otherwise the backlog keeps the cursor moving after the button is let go.
    func press(_ key: Key) {
        guard waiting.insert(key).inserted else { return }
        queue.async {
            DispatchQueue.main.async { self.waiting.remove(key) }
            self.ensureServer()
            let code = key.rawValue
            let command = "e=\(keypad); sendevent $e 1 \(code) 1; sendevent $e 0 0 0; sendevent $e 1 \(code) 0; sendevent $e 0 0 0"
            self.send(command)
        }
    }

    // Returns nil for a key it sent to the TV, so the Mac doesn't also act on it.
    private func type(_ event: NSEvent) -> NSEvent? {
        if !event.modifierFlags.isDisjoint(with: [.command, .control]) { return event }
        if event.keyCode == 53 { typing = false; return nil } // Esc
        let strokes = Stroke.from(event)
        let idle = typedLock.withLock {
            let idle = typed.isEmpty
            if idle || !event.isARepeat { typed += strokes } // as in press(_:), a held key mustn't build a backlog
            return idle
        }
        guard idle, !strokes.isEmpty else { return nil }
        // Whatever is typed while an earlier send is running goes out together in the next one.
        queue.async {
            self.ensureServer()
            let strokes = self.typedLock.withLock {
                defer { self.typed = [] }
                return self.typed
            }
            self.send(Stroke.command(for: strokes), timeout: 3 + 2 * Double(strokes.count))
        }
        return nil
    }

    // Must run on `queue`.
    private func send(_ command: String, timeout: Double = 3) {
        var sent = runADB("-s", tvAddress, "shell", command, timeout: timeout)
        if !sent {
            _ = runADB("connect", tvAddress)
            sent = runADB("-s", tvAddress, "shell", command, timeout: timeout)
        }
        DispatchQueue.main.async { self.unreachable = !sent }
    }

    func stopServer() {
        queue.sync { server?.terminate() }
    }

    // Must run on `queue`. Starts the server if it isn't running, and waits for it, because an adb client that
    // finds no server starts a detached one, which can't reach the TV.
    private func ensureServer() {
        if server?.isRunning == true { return }
        _ = runADB("kill-server") // one left behind by an earlier run of the app (build.sh kills only the app)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["nodaemon", "server"]
        process.environment = adbEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        server = process
        for _ in 0..<40 where process.isRunning && !serverListening() { usleep(50_000) }
    }
}

func serverListening() -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = serverPort.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

struct KeyButton: View {
    @EnvironmentObject var tv: TV
    let key: Key
    let label: String
    var symbol: String? = nil
    var tint: Color? = nil
    var repeats = false

    var body: some View {
        Button { tv.press(key) } label: {
            Group {
                if let symbol { Image(systemName: symbol) } else { Text(label).fontWeight(.semibold) }
            }
            .frame(width: 44, height: 32)
            .contentShape(Rectangle())
        }
        .buttonRepeatBehavior(repeats ? .enabled : .disabled) // hold to keep pressing
        .tint(tint)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct Remote: View {
    @EnvironmentObject var tv: TV

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                if tv.unreachable {
                    Label("Can't reach TV", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if tv.typing {
                    Text("Typing on TV\nEsc to stop")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                KeyButton(key: .power, label: "Off", symbol: "power", tint: .red)
                    .buttonStyle(.borderedProminent)
            }

            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    KeyButton(key: .up, label: "Up", symbol: "chevron.up", repeats: true)
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                }
                GridRow {
                    KeyButton(key: .left, label: "Left", symbol: "chevron.left", repeats: true)
                    KeyButton(key: .ok, label: "OK")
                        .buttonStyle(.borderedProminent)
                    KeyButton(key: .right, label: "Right", symbol: "chevron.right", repeats: true)
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    KeyButton(key: .down, label: "Down", symbol: "chevron.down", repeats: true)
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                }
            }

            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    KeyButton(key: .back, label: "Back", symbol: "arrow.uturn.backward")
                    KeyButton(key: .home, label: "Home", symbol: "house")
                    KeyButton(key: .mute, label: "Mute", symbol: "speaker.slash")
                }
                GridRow {
                    KeyButton(key: .volumeDown, label: "Volume down", symbol: "speaker.minus", repeats: true)
                    Toggle(isOn: $tv.typing) {
                        Image(systemName: "keyboard")
                            .frame(width: 44, height: 32)
                            .contentShape(Rectangle())
                    }
                    .toggleStyle(.button)
                    .help("Type on TV")
                    .accessibilityLabel("Type on TV")
                    KeyButton(key: .volumeUp, label: "Volume up", symbol: "speaker.plus", repeats: true)
                }
            }

            Button("Quit") { tv.stopServer(); NSApp.terminate(nil) }
                .buttonStyle(.link)
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .padding(14)
    }
}

@main
struct TVRemoteApp: App {
    @StateObject private var tv = TV()

    var body: some Scene {
        MenuBarExtra("TV Remote", systemImage: "av.remote") {
            Remote().environmentObject(tv)
        }
        .menuBarExtraStyle(.window)
    }
}
