import Foundation
import Testing
@testable import Ghostty

@Suite
struct ZmxHostClientTests {
    @Test func sessionIDDeterministicAndCompact() {
        let uuid = UUID(uuidString: "550E8400-E29B-41D4-A716-446655440000")!
        let sid = ZmxHostClient.sessionID(for: uuid)
        #expect(sid == "gh-550e8400e29b41d4a716446655440000")
        #expect(sid.utf8.count == 35)
    }

    @Test func attachCommandQuotesArguments() {
        let cmd = ZmxHostClient.attachCommand(
            zmxPath: "/path with spaces/zmx",
            sessionID: "gh-123"
        )
        #expect(cmd == "'/path with spaces/zmx' attach gh-123")
    }

    @Test func launchAgentPlistFields() {
        let plist = ZmxHostClient.launchAgentPlist(
            executablePath: "/Applications/Ghostty.app/Contents/Helpers/ghostty-zmx-host",
            socketPath: "/tmp/zmx-host.sock",
            logPath: "/tmp/zmx-host.log"
        )
        #expect(plist["Label"] as? String == ZmxHostClient.launchAgentLabel)
        #expect(plist["ProgramArguments"] as? [String] == [
            "/Applications/Ghostty.app/Contents/Helpers/ghostty-zmx-host",
            "--socket",
            "/tmp/zmx-host.sock",
        ])
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["ProcessType"] as? String == "Interactive")
    }

    @Test func launchAgentPlistNeedsUpdateDetectsChange() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmx-plist-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plistURL = dir.appendingPathComponent("test.plist")
        let expected = ZmxHostClient.launchAgentPlist(
            executablePath: "/tmp/ghostty-zmx-host",
            socketPath: "/tmp/zmx-host.sock",
            logPath: "/tmp/zmx-host.log"
        )

        #expect(ZmxHostClient.launchAgentPlistNeedsUpdate(at: plistURL, expected: expected))

        let data = try PropertyListSerialization.data(
            fromPropertyList: expected,
            format: .xml,
            options: 0
        )
        try data.write(to: plistURL, options: .atomic)
        #expect(!ZmxHostClient.launchAgentPlistNeedsUpdate(at: plistURL, expected: expected))

        var stale = expected
        stale["ProcessType"] = "Background"
        let staleData = try PropertyListSerialization.data(
            fromPropertyList: stale,
            format: .xml,
            options: 0
        )
        try staleData.write(to: plistURL, options: .atomic)
        #expect(ZmxHostClient.launchAgentPlistNeedsUpdate(at: plistURL, expected: expected))
    }

    @Test func clientEnvironmentSetsGhosttyDefaults() {
        let env = ZmxHostClient.clientEnvironment(additional: ["CUSTOM_VAR": "abc"])
        #expect(env["COLORTERM"] == "truecolor")
        #expect(env["TERM_PROGRAM"] == "ghostty")
        #expect(env["CUSTOM_VAR"] == "abc")
        #expect(env["ZMX_SESSION"] == nil)
        #expect(env["ZMX_SESSION_PREFIX"] == nil)
        #expect(env["ZDOTDIR"] == nil)
    }
}
