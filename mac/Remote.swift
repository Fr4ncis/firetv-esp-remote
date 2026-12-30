// Fire TV ESP Remote: an on-screen remote that sends key names to the ESP32 over USB serial,
// and manages which of the paired Fire TVs the ESP32 talks to.
//
//   FireTVRemote                  the app
//   FireTVRemote --check          self-check against the plugged-in ESP32
//   FireTVRemote --flash          install the bundled firmware on the plugged-in ESP32
//   FireTVRemote --update         install the latest release of this app
//   FireTVRemote --snapshot F.png render the remote to a PNG (no window needed)

import SwiftUI

struct Device: Identifiable, Equatable {
    let id: String  // Bluetooth address
    let state: String  // connected, selected or idle
    let name: String
    var title: String { name.isEmpty ? id : name }
}

final class Remote: ObservableObject {
    @Published var status = "Ready"
    @Published var devices: [Device] = []
    @Published var pairing = false
    @Published var slots = ""  // "3 of 20"
    @Published var fault: String? = "checking…"  // why the ESP32 is not answering on USB; nil while it is
    @Published var flashing = false  // keys and refreshes are dropped meanwhile
    private var refreshing = false  // main thread only
    private var lastUse = Date.distantPast
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "serial")
    private(set) var pending = 0  // main thread only

    func send(_ key: String) {
        guard !flashing else { return }
        pending += 1
        queue.async {
            let reply = self.exchange(key)
            DispatchQueue.main.async {
                self.pending -= 1
                self.status = "\(key): \(reply)"
            }
        }
    }

    /// Sends a pairing or selection command, then reloads the device list.
    func run(_ command: String) {
        send(command)
        refresh()
    }

    /// Switches to a Fire TV, showing it as connecting at once, or stops connecting to one that still is.
    func toggle(_ device: Device) {
        let stop = device.state == "selected"
        if stop && Date().timeIntervalSince(lastUse) < 0.6 { return }  // the second half of a double-click
        if !stop { lastUse = Date() }
        devices = devices.map { Device(id: $0.id, state: $0.id == device.id && !stop ? "selected" : "idle", name: $0.name) }
        run(stop ? "USE NONE" : "USE \(device.id)")
    }

    func refresh() {
        guard !refreshing, !flashing else { return }
        refreshing = true
        queue.async {
            let list = self.transact("LIST")
            DispatchQueue.main.async {
                self.refreshing = false
                let ok = list.reply.hasPrefix("OK ")
                self.fault = ok ? nil : list.reply
                if ok { self.devices = Remote.devices(from: list.detail) }  // keep the list through a board restart
                self.pairing = list.reply.hasSuffix("pairing=1")
                self.slots = ok ? list.reply.dropFirst(3).components(separatedBy: " devices").first ?? "" : ""
            }
        }
    }

    func installFirmware() {
        guard !flashing else { return }
        flashing = true
        fault = "installing firmware…"
        queue.async {
            let result = self.flash()
            DispatchQueue.main.async {
                self.flashing = false
                self.status = "Firmware: \(result)"
                self.refresh()
            }
        }
    }

    /// Writes the bundled firmware with the bundled espflash, leaving the pairings (0x9000 to 0xDFFF) alone.
    func flash() -> String {
        guard let port = Remote.port() else { return "no ESP32 on USB" }
        guard let resources = Bundle.main.resourceURL else { return "not in the app" }
        if fd >= 0 { _ = drop("") }
        for (address, file) in [("0x0", "boot.bin"), ("0xe000", "app.bin")] {
            let tool = Process()
            let output = Pipe()
            tool.executableURL = resources.appendingPathComponent("espflash")
            tool.arguments = ["write-bin", "--chip", "esp32s3", "--port", port, "--non-interactive", "--skip-update-check",
                              address, resources.appendingPathComponent(file).path]
            tool.standardInput = FileHandle.nullDevice
            tool.standardOutput = output
            tool.standardError = output
            do { try tool.run() } catch { return "espflash did not start" }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { if tool.isRunning { tool.terminate() } }
            let log = output.fileHandleForReading.readDataToEndOfFile()
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else {
                FileHandle.standardError.write(log)
                return "failed, replug holding BOOT and retry"
            }
        }
        for _ in 0..<10 {  // the port vanishes for a moment while the board restarts
            Thread.sleep(forTimeInterval: 1)
            if exchange("STATUS").hasPrefix("OK connected=") { return "OK installed" }
        }
        return "installed, now replug the ESP32"
    }

    /// Parses LIST's "DEV <address> <state> <name>" lines; anything else is skipped.
    static func devices(from detail: [String]) -> [Device] {
        detail.compactMap { line in
            let part = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard part.count >= 3, part[0] == "DEV" else { return nil }
            return Device(id: part[1], state: part[2], name: part.count > 3 ? part[3] : "")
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

    /// Starts forwarding the keyboard and keeping the device list current.
    func start() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.refresh() }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            // Alerts and the rename field keep their own keys.
            guard let window = e.window, window.sheetParent == nil, window.attachedSheet == nil,
                  !(window is NSPanel), !(window.firstResponder is NSText) else { return e }
            guard let command = Remote.command(for: e) else { return e }
            // A held key repeats faster than the board answers; skip repeats while one is in flight.
            if !(e.isARepeat && self.pending > 0) {
                self.send(command)
                // Vega's search ignores Backspace and deletes backwards on Forward Delete, which does
                // nothing at the end of the text on Fire OS; with the cursor mid-text both delete.
                if command == "K 2A" { self.send("K 4C") }
            }
            return nil
        }
    }

    /// Writes one command line and returns the firmware's closing OK/ERR line.
    func exchange(_ line: String) -> String { transact(line).reply }

    /// As `exchange`, plus the detail lines printed before the closing line (LIST's devices).
    func transact(_ line: String) -> (detail: [String], reply: String) {
        guard openPort() else { return ([], "no ESP32 on USB") }
        let out = Array((line + "\n").utf8)
        guard write(fd, out, out.count) == out.count else { return ([], drop("write failed")) }
        var detail = [String]()
        var bytes = [UInt8]()
        var byte: UInt8 = 0
        let deadline = Date() + 5  // a board without firmware prints boot errors without end
        while Date() < deadline, read(fd, &byte, 1) == 1 {
            guard byte == 10 else { bytes.append(byte); continue }
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("OK") || text.hasPrefix("ERR") { return (detail, text) }
            detail.append(text)
            bytes = []
        }
        return ([], drop("no reply"))
    }

    // Closing on any failure makes the next press reopen the port, which covers a replug.
    private func drop(_ why: String) -> String {
        tcflush(fd, TCIOFLUSH)
        close(fd)
        fd = -1
        return why
    }

    private static func port() -> String? {
        // shortcut: takes the first usbmodem port, set REMOTE_PORT if another USB serial device is plugged in
        let found = (try? FileManager.default.contentsOfDirectory(atPath: "/dev"))?
            .filter { $0.hasPrefix("cu.usbmodem") }.sorted().first.map { "/dev/" + $0 }
        return ProcessInfo.processInfo.environment["REMOTE_PORT"] ?? found
    }

    private func openPort() -> Bool {
        if fd >= 0 { return true }
        guard let port = Remote.port() else { return false }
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
            Text("Type to send text · ⏎ select · esc back\n⌃H home · ⌃M menu · ⌃P play\n⌃[ ⌃] seek · ⌃- ⌃= volume · ⌃0 mute")
                .font(.system(size: 9))
                .multilineTextAlignment(.center)
                .fixedSize()
                .foregroundStyle(Color(white: 0.45))
        }
        .padding(24)
        .frame(width: 220)
        .background(RoundedRectangle(cornerRadius: 40).fill(Color(white: 0.1)))
        .padding(12)
        .background(Color.black)
    }
}

struct DevicesView: View {
    @EnvironmentObject var remote: Remote
    @EnvironmentObject var updater: Updater
    @State private var renaming: Device?
    @State private var newName = ""
    @State private var forgetting: Device?
    @State private var installing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Fire TVs").font(.headline)
                Spacer()
                Text(remote.slots).font(.caption).foregroundStyle(Color(white: 0.6))
            }
            HStack(spacing: 6) {
                Circle().fill(remote.fault == nil ? Color.green : Color.red).frame(width: 8, height: 8)
                Text(remote.fault.map { "Serial: \($0)" } ?? "ESP32 connected on USB").font(.caption)
                Spacer(minLength: 0)
                Button { installing = true } label: { Image(systemName: "square.and.arrow.down") }
                    .buttonStyle(.plain).disabled(remote.flashing || updater.busy)
                    .help("Install firmware on the ESP32").accessibilityLabel("Install firmware on the ESP32")
                Button { remote.run("REBOOT") } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Restart the ESP32").accessibilityLabel("Restart the ESP32")
            }
            if remote.devices.isEmpty {
                Text("None paired yet.").font(.caption).foregroundStyle(Color(white: 0.6))
            }
            VStack(spacing: 3) {
                ForEach(remote.devices) { device in row(device) }
            }
            Spacer(minLength: 0)
            Button { remote.run("PAIR") } label: {
                Text(remote.pairing ? "Waiting for a Fire TV…" : "Pair a new Fire TV")
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: remote.pairing ? 0.16 : 0.28)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(remote.pairing)
            Text("Pairing lasts 60 s and pauses the current Fire TV meanwhile. Click a Fire TV to switch to it, or to stop while it connects.")
                .font(.system(size: 10))
                .foregroundStyle(Color(white: 0.6))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(width: 250)
        .frame(maxHeight: .infinity, alignment: .top)
        .alert("Install the firmware on the ESP32?", isPresented: $installing) {
            Button("Install") { remote.installFirmware() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces whatever the ESP32-S3 on USB is running. Paired Fire TVs are kept. Leave it plugged in until it finishes.")
        }
        .alert("Rename Fire TV", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { device in
            TextField("Name", text: $newName)
            Button("Rename") { remote.run("NAME \(device.id) \(newName)") }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Forget this Fire TV?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { device in
            Button("Forget", role: .destructive) { remote.run("FORGET \(device.id)") }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text("\(device.title) will have to be paired again before the remote can control it.")
        }
    }

    private func row(_ device: Device) -> some View {
        HStack(spacing: 8) {
            Button { remote.toggle(device) } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(device.state == "connected" ? Color.green : device.state == "selected" ? Color.orange : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(device.title).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if device.state == "selected" {
                        ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(device.state == "selected" ? "Stop connecting" : "\(device.id), \(device.state)")
            .accessibilityLabel(device.state == "selected" ? "\(device.title), connecting, stop" : "\(device.title), \(device.state)")
            Button { newName = device.name; renaming = device } label: { Image(systemName: "pencil") }
                .buttonStyle(.plain).help("Rename").accessibilityLabel("Rename \(device.title)")
            Button { forgetting = device } label: { Image(systemName: "trash") }
                .buttonStyle(.plain).help("Forget").accessibilityLabel("Forget \(device.title)")
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(device.state == "idle" ? Color.clear : Color(white: 0.22)))
    }
}

struct ContentView: View {
    @EnvironmentObject var remote: Remote
    @EnvironmentObject var updater: Updater

    var body: some View {
        HStack(spacing: 0) {
            RemoteView()
            DevicesView()
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .alert("Update available", isPresented: Binding(get: { updater.offer != nil }, set: { if !$0 { updater.offer = nil } }), presenting: updater.offer) { release in
            Button("Install and Relaunch") {
                if remote.flashing { updater.notice = "Wait for the firmware to finish installing, then check again." } else { updater.install(release) }
            }
            Button("Later", role: .cancel) {}
        } message: { release in
            Text("Version \(release.version) is available; you have \(Updater.version).")
        }
        .alert("Software update", isPresented: Binding(get: { updater.notice != nil }, set: { if !$0 { updater.notice = nil } }), presenting: updater.notice) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }
}

struct RemoteApp: App {
    @StateObject private var remote = Remote()
    @StateObject private var updater = Updater()

    var body: some Scene {
        WindowGroup("Fire TV ESP Remote") {
            ContentView().environmentObject(remote).environmentObject(updater).onAppear {
                remote.start()
                updater.check()
            }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check(manual: true) }.disabled(updater.busy)
            }
        }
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
            precondition(remote.transact("LIST").reply.hasPrefix("OK "), "LIST")
            precondition(Remote.devices(from: ["DEV aa:bb selected Living room TV", "# noise", "DEV cc:dd idle"])
                == [Device(id: "aa:bb", state: "selected", name: "Living room TV"), Device(id: "cc:dd", state: "idle", name: "")], "device lines")
            precondition(Updater.newer("0.10.0", than: "0.9.9") && !Updater.newer("0.2.0", than: "0.2.0") && !Updater.newer("0.1.9", than: "0.2.0"), "versions")
            print("serial ok, key mapping ok, device list ok, versions ok")
        } else if args.contains("--flash") {
            let result = Remote().flash()
            print(result)
            exit(result.hasPrefix("OK") ? 0 : 1)
        } else if args.contains("--update") {
            Task.detached {
                do {
                    guard let release = try await Updater.latest() else { print("\(Updater.version) is the latest"); exit(0) }
                    try await Updater.replaceApp(with: release)
                    print("updated \(Updater.version) to \(release.version)")
                    exit(0)
                } catch { print("failed: \(error.localizedDescription)"); exit(1) }
            }
            dispatchMain()
        } else if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let remote = Remote()
            let list = remote.transact("LIST")
            remote.devices = Remote.devices(from: list.detail)
            remote.fault = list.reply.hasPrefix("OK ") ? nil : list.reply
            remote.slots = remote.fault == nil ? list.reply.dropFirst(3).components(separatedBy: " devices").first ?? "" : ""
            let renderer = ImageRenderer(content: ContentView().environmentObject(remote).environmentObject(Updater()))
            renderer.scale = 2
            let png = renderer.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
            try! png!.write(to: URL(fileURLWithPath: args[i + 1]))
        } else {
            RemoteApp.main()
        }
    }
}
