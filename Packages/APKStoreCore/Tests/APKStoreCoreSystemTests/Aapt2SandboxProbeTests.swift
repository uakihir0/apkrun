import APKStoreCoreTestSupport
import Foundation
import XCTest

@testable import APKStoreCore

/// Replays the `apk-signing-block` and `aapt2-badging` seed corpora
/// (test-strategy.md §7.2, #92) and probes the aapt2 sandbox-exec profile
/// (security-model.md §9 SR-06): writes and networking must be denied, reads
/// of the tool, the staged APK, and the ticket directory allowed.
final class Aapt2SandboxProbeTests: XCTestCase {
    private func corpusFiles(_ target: String) throws -> [URL] {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // APKStoreCoreSystemTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // APKStoreCore
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("Tests/Fixtures/fuzz/\(target)")
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty, "\(target) corpus must not be empty")
        return files
    }

    func testSigningBlockCorpus() throws {
        for file in try corpusFiles("apk-signing-block") {
            try Data(contentsOf: file).withUnsafeBytes { buffer in
                APKStoreCoreFuzzEntries.apkSigningBlock(
                    buffer.bindMemory(to: UInt8.self))
            }
        }
    }

    func testAapt2BadgingCorpus() throws {
        for file in try corpusFiles("aapt2-badging") {
            try Data(contentsOf: file).withUnsafeBytes { buffer in
                APKStoreCoreFuzzEntries.aapt2Badging(
                    buffer.bindMemory(to: UInt8.self))
            }
        }
    }

    /// T1 probe of `APKInspector.sandboxProfile` — every probe runs
    /// `sandbox-exec -p <profile> <tool> <args>` with the probe binary as the
    /// profile's tool literal: the initial exec image must be the allowed
    /// literal, so probing through `/bin/sh` can never start (the profile
    /// allows exec of the tool only). Requires /usr/bin/sandbox-exec.
    func testAapt2SandboxProfileDeniesWritesAndNetwork() throws {
        let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        guard FileManager.default.isExecutableFile(atPath: sandbox.path) else {
            throw XCTSkip("sandbox-exec missing")
        }
        let ticket = FileManager.default.temporaryDirectory
            .appendingPathComponent("aapt2-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: ticket, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ticket) }
        let apk = ticket.appendingPathComponent("app.apk")
        try Data("PK".utf8).write(to: apk)

        func probe(_ tool: String, _ arguments: [String] = []) -> Int32 {
            let toolURL = URL(fileURLWithPath: tool)
            let process = Process()
            process.executableURL = sandbox
            process.arguments =
                [
                    "-p",
                    APKInspector.sandboxProfile(tool: toolURL, apk: apk, importDirectory: ticket),
                    tool,
                ] + arguments
            // Pipes, not /dev/null: the probe binaries fstat their output
            // streams and the profile denies file metadata on /dev/null,
            // which fails even reads the profile allows. A pipe has no path
            // for the sandbox to check, and every probe output fits the pipe
            // buffer easily.
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try? process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        // A bare tool run and reads the profile allows must succeed.
        XCTAssertEqual(probe("/usr/bin/true"), 0, "sandboxed exec baseline")
        XCTAssertEqual(probe("/bin/cat", [apk.path]), 0, "APK read")
        // Reads outside the tool, the APK, and the ticket must fail.
        XCTAssertNotEqual(probe("/bin/cat", ["/etc/passwd"]), 0, "outside read")
        // Writes must fail even inside the ticket: the profile grants reads
        // only, and aapt2 prints everything to standard output.
        XCTAssertNotEqual(probe("/usr/bin/touch", ["/tmp/apkrun-sandbox-probe"]), 0, "/tmp write")
        XCTAssertNotEqual(
            probe("/usr/bin/touch", [ticket.appendingPathComponent("write").path]), 0,
            "ticket write")
        // Network use must fail against a listener that really accepts
        // connections, so a refused connection cannot pass vacuously.
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertNotEqual(listener, -1)
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.bind(listener, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                _ = Darwin.getsockname(listener, rebound, &length)
            }
        }
        let port = Int(UInt16(bigEndian: actual.sin_port))
        XCTAssertNotEqual(
            probe("/usr/bin/nc", ["-z", "127.0.0.1", String(port)]), 0, "loopback net")
    }
}
