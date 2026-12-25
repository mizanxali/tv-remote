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

func runADB(_ args: String...) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: adb)
    process.arguments = args
    process.environment = adbEnvironment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return false }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

final class TV: ObservableObject {
    @Published var unreachable = false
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
            var sent = runADB("-s", tvAddress, "shell", command)
            if !sent {
                _ = runADB("connect", tvAddress)
                sent = runADB("-s", tvAddress, "shell", command)
            }
            DispatchQueue.main.async { self.unreachable = !sent }
        }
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
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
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
