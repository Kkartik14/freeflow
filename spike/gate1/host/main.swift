// Gate 1 spike host — THROWAWAY.
//
// Minimal Swift parent that launches the compiled runtime as a child process and
// drives it over a Unix domain socket, to prove the process boundary, the launch
// environment, SQLite persistence across restart, and crash observation.
//
// This is not the production sidecar lifecycle. Protocol v1 framing, handshake,
// launch secrets, and event ordering are Milestone 4.

import Foundation

// Unbuffered, so a stall is visible at the line it stalls on rather than being
// hidden in a block buffer when stdout is redirected.
setvbuf(stdout, nil, _IONBF, 0)

let binaryPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "spike/gate1/out/sidecar-hardened"

// sockaddr_un.sun_path is 104 bytes on macOS including the terminator. The
// per-user temp directory plus a UUID already reaches 104, so a socket under
// NSTemporaryDirectory() cannot be addressed at all. plan-audit.md called this
// out; the spike reproduced it. Use a short bounded runtime path instead.
let shortToken = String(UUID().uuidString.prefix(8))
let runtimeDirectory = URL(fileURLWithPath: "/tmp/g1-\(shortToken)", isDirectory: true)
try FileManager.default.createDirectory(
    at: runtimeDirectory,
    withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700]
)
let socketPath = runtimeDirectory.appendingPathComponent("s.sock").path
let databasePath = runtimeDirectory.appendingPathComponent("spike.sqlite").path

var failures: [String] = []

/// Writes straight to fd 2 so progress is visible even when stdout is redirected
/// into a pipe, and a stall is attributable to the last line printed.
func say(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func check(_ label: String, _ condition: Bool) {
    say("\(condition ? "ok  " : "FAIL") \(label)")
    if !condition { failures.append(label) }
}

// MARK: - Child process

func launch() -> Process {
    // A SIGKILLed child leaves its socket file behind. Removing it here means
    // `waitForSocket` observes the *new* server binding rather than the corpse.
    try? FileManager.default.removeItem(atPath: socketPath)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: binaryPath)
    // Minimal sanitized environment: only what the child needs. Nothing is
    // inherited from the parent, so BUN_BE_BUN/BUN_OPTIONS/DYLD_* cannot reach
    // the child through our launch path.
    process.environment = [
        "SPIKE_SOCKET": socketPath,
        "SPIKE_DB": databasePath,
        "PATH": "/usr/bin:/bin"
    ]
    // A hostile working directory must not influence the child.
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try! process.run()
    return process
}

func waitForSocket(timeout: TimeInterval = 10) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: socketPath) { return true }
        usleep(5_000)
    }
    return false
}

// MARK: - Unix domain socket client

func request(_ json: String) -> [String: Any]? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    // Bounded read: a child that accepts but never answers must not stall the host.
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: pathBytes.count + 1) { destination in
            for (index, byte) in pathBytes.enumerated() { destination[index] = CChar(bitPattern: byte) }
            destination[pathBytes.count] = 0
        }
    }

    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return nil }

    let payload = json + "\n"
    _ = payload.withCString { write(fd, $0, strlen($0)) }

    var buffer = [UInt8](repeating: 0, count: 8192)
    let count = read(fd, &buffer, buffer.count)
    guard count > 0 else { return nil }

    let data = Data(buffer[0..<count])
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

// MARK: - Spike

say("runtime dir: \(runtimeDirectory.path)")
say("binary:      \(binaryPath)")
say("socket path: \(socketPath.utf8.count) bytes (sun_path limit \(MemoryLayout.size(ofValue: sockaddr_un().sun_path)))\n")

var child = launch()
check("child process launched", waitForSocket())

let health = request(#"{"op":"health"}"#)
check("health responds", health?["ok"] as? Bool == true)
let firstPID = health?["pid"] as? Int ?? -1
say("     child pid \(firstPID), bun \(health?["bun"] as? String ?? "?"), schema \(health?["schemaVersion"] as? Int ?? -1)")

check("schema migrated to version 2", health?["schemaVersion"] as? Int == 2)

let echo = request(#"{"op":"echo","payload":{"n":42}}"#)
check("echo round-trips a payload", (echo?["payload"] as? [String: Any])?["n"] as? Int == 42)

_ = request(#"{"op":"db.put","key":"persisted","value":"before-crash"}"#)
check("value reads back before crash", (request(#"{"op":"db.get","key":"persisted"}"#)?["value"] as? String) == "before-crash")

// A hostile ambient environment must not reach the child through our launch.
let environment = request(#"{"op":"env"}"#)?["env"] as? [String: Any]
check("child cannot see BUN_BE_BUN", environment?["sawBunBeBun"] is NSNull || environment?["sawBunBeBun"] == nil)
check("child cannot see BUN_OPTIONS", environment?["sawBunOptions"] is NSNull || environment?["sawBunOptions"] == nil)
check("child cannot see a planted .env", environment?["sawDotenvMarker"] is NSNull || environment?["sawDotenvMarker"] == nil)
check("child working directory is not inherited", environment?["cwd"] as? String == "/")

// MARK: Crash and restart

say("\n-- crashing the child --")
_ = request(#"{"op":"crash"}"#)
child.waitUntilExit()
check("parent observes abnormal termination", child.terminationStatus != 0 || child.terminationReason == .uncaughtSignal)
say("     termination status \(child.terminationStatus), reason \(child.terminationReason.rawValue)")

child = launch()
check("child restarts after crash", waitForSocket())

let restarted = request(#"{"op":"health"}"#)
let secondPID = restarted?["pid"] as? Int ?? -1
check("restart produced a new process", secondPID != firstPID && secondPID > 0)
say("     new child pid \(secondPID)")

check(
    "SQLite data survived the crash",
    (request(#"{"op":"db.get","key":"persisted"}"#)?["value"] as? String) == "before-crash"
)

// Shutdown is bounded and escalates rather than blocking on waitUntilExit, so a
// child that ignores SIGTERM cannot strand the parent.
child.terminate()
let shutdownDeadline = Date().addingTimeInterval(3)
while child.isRunning && Date() < shutdownDeadline { usleep(50_000) }
let exitedOnSIGTERM = !child.isRunning
check("child exits on SIGTERM within 3s", exitedOnSIGTERM)
if !exitedOnSIGTERM {
    say("     SIGTERM ignored; escalating to SIGKILL")
    kill(child.processIdentifier, SIGKILL)
    child.waitUntilExit()
}
try? FileManager.default.removeItem(at: runtimeDirectory)

say("\n\(failures.isEmpty ? "ALL HOST CHECKS PASSED" : "\(failures.count) HOST CHECK(S) FAILED")")
exit(failures.isEmpty ? 0 : 1)
