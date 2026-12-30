// Self-update from the public release bucket, which mac/release.sh fills. latest.json is signed with an
// Ed25519 key kept in the release Mac's Keychain, so a tampered bucket or download cannot install code.

import CryptoKit
import SwiftUI

struct Release: Decodable {
    let version, sha256, url, signature: String

    /// The bytes the release key signs: everything the app acts on.
    var message: Data { Data("firetv-remote \(version) \(sha256) \(url)".utf8) }

    func isSigned(by key: String) -> Bool {
        guard let raw = Data(base64Encoded: key), let signature = Data(base64Encoded: signature),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        return key.isValidSignature(signature, for: message)
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ why: String) { errorDescription = why }
}

@MainActor final class Updater: ObservableObject {
    @Published var offer: Release?
    @Published var notice: String?
    @Published var busy = false  // downloading; installing firmware is off meanwhile, as a relaunch would cut it short

    nonisolated static let publicKey = "t+KTgKYIbR7LZqBwW5V1SvhEb0kTq9AReQp10Gly6gI="
    nonisolated static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    // shortcut: checks once per launch and from the menu; add a daily timer if the app stays open for weeks
    func check(manual: Bool = false) {
        guard !busy else { return }
        Task {
            do {
                offer = try await Updater.latest()
                if manual && offer == nil { notice = "Version \(Updater.version) is the latest." }
            } catch {
                if manual { notice = "Could not check for updates: \(error.localizedDescription)" }
            }
        }
    }

    func install(_ release: Release) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await Updater.replaceApp(with: release)
                Updater.relaunch()
            } catch {
                busy = false
                notice = "The update failed: \(error.localizedDescription)"
            }
        }
    }

    /// The published release if it is newer than this app and genuinely signed.
    nonisolated static func latest() async throws -> Release? {
        // REMOTE_FEED points a test at another manifest; the signature is still required
        let feed = ProcessInfo.processInfo.environment["REMOTE_FEED"]
            ?? "https://firetv-esp-remote-releases.s3.eu-west-1.amazonaws.com/latest.json"
        let release = try JSONDecoder().decode(Release.self, from: await fetch(feed))
        guard newer(release.version, than: version) else { return nil }
        guard release.isSigned(by: publicKey) else { throw UpdateError("the release signature does not match") }
        return release
    }

    nonisolated static func newer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    nonisolated static func replaceApp(with release: Release) async throws {
        let zip = try await fetch(release.url)
        guard SHA256.hash(data: zip).map({ String(format: "%02x", $0) }).joined() == release.sha256 else {
            throw UpdateError("the download is corrupt")
        }
        let files = FileManager.default
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { throw UpdateError("not running from an app bundle") }
        let dir = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("update.zip")
        try zip.write(to: archive)
        let ditto = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-x", "-k", archive.path, dir.path])
        ditto.waitUntilExit()
        let unpacked = try files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        guard ditto.terminationStatus == 0, let new = unpacked.first(where: { $0.pathExtension == "app" }), files.isExecutableFile(atPath: new.path + "/Contents/MacOS/FireTVRemote") else {
            throw UpdateError("the download holds no app")
        }
        _ = try files.replaceItemAt(app, withItemAt: new)
    }

    /// Quits, and has a small shell open the new app once this one is gone.
    static func relaunch() {
        _ = try? Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: [
            "-c", "while kill -0 $1 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath])
        NSApp.terminate(nil)
    }

    nonisolated private static func fetch(_ address: String) async throws -> Data {
        guard let url = URL(string: address) else { throw UpdateError("bad address") }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw UpdateError("the server answered \(http.statusCode)") }
        return data
    }
}
