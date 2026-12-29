// Fire TV Remote: an on-screen remote that sends key names to the ESP32 over USB serial.
//
//   FireTVRemote                  the app
//   FireTVRemote --check          self-check against the plugged-in ESP32
//   FireTVRemote --snapshot F.png render the remote to a PNG (no window needed)

import SwiftUI

final class Remote: ObservableObject {
    @Published var status = "Ready"
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "serial")
    private(set) var pending = 0  // main thread only

    func send(_ key: String) {
        pending += 1
        queue.async {
            let reply = self.exchange(key)
            DispatchQueue.main.async {
                self.pending -= 1
                self.status = "\(key): \(reply)"
            }
        }
    }

    /// The command a key press stands for, or nil to leave the event to macOS.
    static func command(for e: NSEvent) -> String? {
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        if mods == .control {
            let media = ["h": "HOME", "m": "MENU", "p": "PLAY", "[": "REW", "]": "FF", "-": "VOLDOWN", "=": "VOLUP", "0": "MUTE"]
            return media[e.charactersIgnoringModifiers ?? ""]
        }
        guard mods.isEmpty else { return nil }  // Cmd-Q, Cmd-W and the like stay with macOS
        switch e.keyCode {
        case 126: return "UP"
        case 125: return "DOWN"
        case 123: return "LEFT"
        case 124: return "RIGHT"
        case 36, 76: return "SELECT"
        case 53: return "BACK"
        case 51: return "K 2A"  // Backspace
        default:
            guard let c = e.characters, c.unicodeScalars.count == 1, let u = c.unicodeScalars.first,
                  (0x20...0x7E).contains(u.value) else { return nil }
            return "TEXT " + c
        }
    }

    func watchKeyboard() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard let command = Remote.command(for: e) else { return e }
            // A held key repeats faster than the board answers; skip repeats while one is in flight.
            if !(e.isARepeat && self.pending > 0) { self.send(command) }
            return nil
        }
    }

    /// Writes one command line and returns the firmware's reply line.
    func exchange(_ line: String) -> String {
        guard openPort() else { return "no ESP32 on USB" }
        let out = Array((line + "\n").utf8)
        guard write(fd, out, out.count) == out.count else { return drop("write failed") }
        var reply = [UInt8]()
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1 {
            if byte == 10 { return String(decoding: reply, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            reply.append(byte)
        }
        return drop("no reply")
    }

    // Closing on any failure makes the next press reopen the port, which covers a replug.
    private func drop(_ why: String) -> String {
        close(fd)
        fd = -1
        return why
    }

    private func openPort() -> Bool {
        if fd >= 0 { return true }
        // shortcut: takes the first usbmodem port, set REMOTE_PORT if another USB serial device is plugged in
        let found = (try? FileManager.default.contentsOfDirectory(atPath: "/dev"))?
            .filter { $0.hasPrefix("cu.usbmodem") }.sorted().first.map { "/dev/" + $0 }
        guard let port = ProcessInfo.processInfo.environment["REMOTE_PORT"] ?? found else { return false }
        fd = open(port, O_RDWR | O_NOCTTY)
        guard fd >= 0 else { return false }
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        t.c_cc.16 = 0  // VMIN: read() may return nothing...
        t.c_cc.17 = 30  // VTIME: ...after 3 s, so a dead board cannot hang the queue
        tcsetattr(fd, TCSANOW, &t)
        tcflush(fd, TCIOFLUSH)
        return true
    }
}

struct KeyButton: View {
    @EnvironmentObject var remote: Remote
    let key: String
    let icon: String
    var size: CGFloat = 46
    var tint: Color = .white
    var fill: Color = Color(white: 0.24)

    var body: some View {
        Button { remote.send(key) } label: {
            Image(systemName: icon)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(key.capitalized)
        .accessibilityLabel(key.capitalized)
    }
}

struct RemoteView: View {
    @EnvironmentObject var remote: Remote

    var body: some View {
        VStack(spacing: 20) {
            HStack {
                KeyButton(key: "POWER", icon: "power", size: 36, tint: .red)
                Spacer()
                KeyButton(key: "ADVERTISE", icon: "antenna.radiowaves.left.and.right", size: 36)
            }
            ZStack {
                Circle().fill(Color(white: 0.2))
                KeyButton(key: "UP", icon: "chevron.up", fill: .clear).offset(y: -58)
                KeyButton(key: "DOWN", icon: "chevron.down", fill: .clear).offset(y: 58)
                KeyButton(key: "LEFT", icon: "chevron.left", fill: .clear).offset(x: -58)
                KeyButton(key: "RIGHT", icon: "chevron.right", fill: .clear).offset(x: 58)
                KeyButton(key: "SELECT", icon: "circle.fill", size: 64, tint: .clear, fill: Color(white: 0.34))
            }
            .frame(width: 172, height: 172)
            HStack(spacing: 17) {
                KeyButton(key: "BACK", icon: "arrow.uturn.backward")
                KeyButton(key: "HOME", icon: "house.fill")
                KeyButton(key: "MENU", icon: "line.3.horizontal")
            }
            HStack(spacing: 17) {
                KeyButton(key: "REW", icon: "backward.fill")
                KeyButton(key: "PLAY", icon: "playpause.fill")
                KeyButton(key: "FF", icon: "forward.fill")
            }
            HStack(spacing: 17) {
                KeyButton(key: "VOLDOWN", icon: "speaker.minus.fill")
                KeyButton(key: "MUTE", icon: "speaker.slash.fill")
                KeyButton(key: "VOLUP", icon: "speaker.plus.fill")
            }
            Text(remote.status)
                .font(.caption.monospaced())
                .foregroundStyle(remote.status.contains(": OK") || remote.status == "Ready" ? Color.gray : Color.orange)
                .lineLimit(1)
            Text("Type to send text · ⏎ select · esc back\n⌃H home · ⌃M menu · ⌃P play · ⌃[ ⌃] seek\n⌃- ⌃= volume · ⌃0 mute")
                .font(.system(size: 9))
                .multilineTextAlignment(.center)
                .foregroundStyle(Color(white: 0.45))
        }
        .padding(24)
        .frame(width: 220)
        .background(RoundedRectangle(cornerRadius: 40).fill(Color(white: 0.1)))
        .padding(12)
        .background(Color.black)
    }
}

struct RemoteApp: App {
    @StateObject private var remote = Remote()

    var body: some Scene {
        WindowGroup("Fire TV Remote") {
            RemoteView().environmentObject(remote).onAppear { remote.watchKeyboard() }
        }
        .windowResizability(.contentSize)
    }
}

@main
enum Main {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.contains("--check") {
            let remote = Remote()
            precondition(remote.exchange("STATUS").hasPrefix("OK connected="), "STATUS")
            precondition(remote.exchange("NOPE") == "ERR unknown command", "unknown command")
            func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> String? {
                Remote.command(for: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars.lowercased(),
                    isARepeat: false, keyCode: code)!)
            }
            precondition(key(126, "\u{F700}") == "UP" && key(36, "\r") == "SELECT" && key(51, "\u{7F}") == "K 2A", "navigation keys")
            precondition(key(0, "a") == "TEXT a" && key(0, "A", .shift) == "TEXT A" && key(49, " ") == "TEXT  ", "typing")
            precondition(key(4, "h", .control) == "HOME" && key(12, "q", .command) == nil && key(0, "é") == nil, "modifiers")
            print("serial ok, key mapping ok")
        } else if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let renderer = ImageRenderer(content: RemoteView().environmentObject(Remote()))
            renderer.scale = 2
            let png = renderer.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
            try! png!.write(to: URL(fileURLWithPath: args[i + 1]))
        } else {
            RemoteApp.main()
        }
    }
}
