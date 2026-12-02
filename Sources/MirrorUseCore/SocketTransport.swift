import Darwin
import Foundation

/// Local-only Unix domain socket transport (`0600` user permissions) connecting CLI / MCP clients
/// to the persistent `MirrorUse.app` background daemon. Never opens any TCP/UDP network port.
public enum SocketTransport {
    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["MIRROR_USE_SOCKET"], !env.isEmpty {
            return env
        }
        return "/tmp/iphone-mirror-use-\(getuid()).sock"
    }

    public static var defaultAppBundlePath: String {
        if let env = ProcessInfo.processInfo.environment["MIRROR_USE_APP"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        // A root-owned install (scripts/build-app.sh --system) wins over a user-writable one.
        if FileManager.default.fileExists(atPath: InstallTrust.systemAppPath) { return InstallTrust.systemAppPath }
        return ("~/Applications/MirrorUse.app" as NSString).expandingTildeInPath
    }

    // MARK: - Length-Prefixed Framing

    public static func writeFrame(fd: Int32, payload: Data) throws {
        var lenBE = UInt32(payload.count).bigEndian
        let header = Data(bytes: &lenBE, count: 4)
        try writeAll(fd: fd, data: header)
        try writeAll(fd: fd, data: payload)
    }

    public static func readFrame(fd: Int32, maxBytes: Int = 64 * 1024 * 1024) throws -> Data {
        let header = try readExact(fd: fd, count: 4)
        let len = header.withUnsafeBytes { ptr -> UInt32 in
            ptr.load(as: UInt32.self).bigEndian
        }
        guard len > 0, Int(len) <= maxBytes else {
            throw MirrorUseError.transportError("Invalid frame length \(len).")
        }
        return try readExact(fd: fd, count: Int(len))
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MirrorUseError.transportError("Socket write failed: \(String(cString: strerror(errno)))")
                }
                written += n
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        var buffer = Data(count: count)
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MirrorUseError.transportError("Socket read failed: \(String(cString: strerror(errno)))")
                }
                if n == 0 {
                    throw MirrorUseError.transportError("Socket closed prematurely.")
                }
                offset += n
            }
        }
        return buffer
    }

    // MARK: - Client

    public static func isDaemonAlive(socketPath: String = defaultSocketPath) -> Bool {
        guard let resp = try? send(
            DaemonRequest(method: "ping"),
            socketPath: socketPath,
            autoStart: false
        ) else {
            return false
        }
        return resp.ok
    }

    public static func send(
        _ request: DaemonRequest,
        socketPath: String = defaultSocketPath,
        autoStart: Bool = true
    ) throws -> DaemonResponse {
        do {
            return try sendOnce(request, socketPath: socketPath, timeoutSec: 45)
        } catch MirrorUseError.daemonUnreachable(let detail) {
            // Only retry when the request never reached the daemon. After a send (e.g. a read
            // timeout while a slow action runs) a retry could perform the action twice.
            guard autoStart, FileManager.default.fileExists(atPath: defaultAppBundlePath) else {
                throw MirrorUseError.daemonUnreachable(detail)
            }
            try launchDaemonBundle(socketPath: socketPath)
            return try sendOnce(request, socketPath: socketPath, timeoutSec: 45)
        }
    }

    /// Fast, non-blocking best-effort RPC for quick checks of the running daemon (health, pause state).
    public static func sendFast(
        _ request: DaemonRequest,
        socketPath: String = defaultSocketPath
    ) -> DaemonResponse? {
        try? sendOnce(request, socketPath: socketPath, timeoutSec: 1)
    }

    public static func launchDaemonBundle(socketPath: String = defaultSocketPath) throws {
        let appPath = defaultAppBundlePath
        guard FileManager.default.fileExists(atPath: appPath) else {
            throw MirrorUseError.transportError("MirrorUse.app not found at \(appPath). Run ./scripts/build-app.sh.")
        }

        // Launch in background (-g = do not bring to foreground / do not steal focus).
        // Do NOT pass -j (hidden), otherwise macOS suppresses floating HUD NSPanels.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", appPath, "--args", "daemon", "--socket", socketPath]
        try proc.run()
        proc.waitUntilExit()

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if let resp = try? sendOnce(DaemonRequest(method: "ping"), socketPath: socketPath), resp.ok {
                return
            }
            usleep(100_000)
        }
        throw MirrorUseError.transportError("MirrorUse.app daemon did not respond on \(socketPath) within 4s.")
    }

    private static func sendOnce(_ request: DaemonRequest, socketPath: String, timeoutSec: Int = 45) throws -> DaemonResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MirrorUseError.transportError("socket() failed: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw MirrorUseError.transportError("Socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            throw MirrorUseError.daemonUnreachable("Cannot connect to daemon at \(socketPath): \(String(cString: strerror(errno)))")
        }

        let reqData = try JSONEncoder().encode(request)
        try writeFrame(fd: fd, payload: reqData)
        let respData = try readFrame(fd: fd)
        return try JSONDecoder().decode(DaemonResponse.self, from: respData)
    }

    // MARK: - Server (Daemon Loop)

    private static let inFlightLock = NSLock()
    nonisolated(unsafe) private static var inFlight = 0

    private static func requestStarted() {
        inFlightLock.lock(); inFlight += 1; inFlightLock.unlock()
    }

    private static func requestFinished() {
        inFlightLock.lock(); inFlight -= 1; inFlightLock.unlock()
    }

    /// Requests the daemon is serving right now (0 = safe to restart into a newer build).
    public static var activeRequests: Int {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlight
    }

    public static func runServer(socketPath: String = defaultSocketPath, engine: MirrorEngine) throws -> Never {
        signal(SIGPIPE, SIG_IGN)
        unlink(socketPath)

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            throw MirrorUseError.transportError("socket() failed: \(String(cString: strerror(errno)))")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(listenFD)
            throw MirrorUseError.transportError("Socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(listenFD)
            throw MirrorUseError.transportError("bind(\(socketPath)) failed: \(String(cString: strerror(errno)))")
        }

        // Restrict socket strictly to current macOS user (owner rw only).
        chmod(socketPath, 0o600)

        guard Darwin.listen(listenFD, 16) == 0 else {
            Darwin.close(listenFD)
            throw MirrorUseError.transportError("listen() failed: \(String(cString: strerror(errno)))")
        }

        fputs("[mirror-use daemon] listening on \(socketPath) (pid=\(getpid()))\n", stderr)
        // Don't leak the listening socket into a re-exec'd newer build of the daemon.
        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)

        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                usleep(50_000)
                continue
            }

            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            requestStarted()
            Task {
                defer {
                    Darwin.close(clientFD)
                    requestFinished()
                }
                // Who is asking comes from the kernel (the socket's peer process), never from the request.
                let caller = CallerIdentity.ofSocketPeer(clientFD)
                do {
                    let frame = try readFrame(fd: clientFD)
                    let req = try JSONDecoder().decode(DaemonRequest.self, from: frame)
                    if req.method == "shutdown" {
                        engine.record(event: "shutdown", caller: caller)
                        let ok = DaemonResponse(id: req.id, ok: true, resultJSON: Data("{\"stopping\":true}".utf8))
                        try? writeFrame(fd: clientFD, payload: try JSONEncoder().encode(ok))
                        unlink(socketPath)
                        exit(0)
                    }
                    let resp = await engine.dispatch(req, caller: caller)
                    let out = try JSONEncoder().encode(resp)
                    try writeFrame(fd: clientFD, payload: out)
                } catch {
                    let errResp = DaemonResponse(id: "error", ok: false, error: error.localizedDescription)
                    if let out = try? JSONEncoder().encode(errResp) {
                        try? writeFrame(fd: clientFD, payload: out)
                    }
                }
            }
        }
    }
}
