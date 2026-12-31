// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import Darwin
import Foundation

public enum AgentIPCError: Error, LocalizedError, Sendable {
    case invalidSocketPath(String)
    case insecureDirectory(String)
    case socketFailed(String, Int32)
    case appBundleNotFound
    case agentStartTimeout(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let path):
            return "Invalid Unix domain socket path: \(path)"
        case .insecureDirectory(let dir):
            return "Unix socket directory is not owned by the current user: \(dir)"
        case .socketFailed(let op, let code):
            let msg = String(cString: strerror(code))
            return "Unix socket \(op) failed (\(code)): \(msg)"
        case .appBundleNotFound:
            return "Could not locate RiptideMacOSDriver.app (install via `brew install --cask ghchinoy/tap/riptide-macos-driver` or run `make bundle`)."
        case .agentStartTimeout(let path):
            return "Timed out waiting for RiptideMacOSDriver.app Aqua agent socket at \(path)"
        }
    }
}

public struct AgentMetadata: Sendable, Codable, Equatable {
    public let pid: Int32
    public let version: String
    public let executablePath: String
    public let bundlePath: String
    public let socketPath: String
    public let startedAt: String

    enum CodingKeys: String, CodingKey {
        case pid
        case version
        case executablePath = "executable_path"
        case bundlePath = "bundle_path"
        case socketPath = "socket_path"
        case startedAt = "started_at"
    }
}

public enum AgentIPC {
    /// Returns the default per-user Unix domain socket path under `/tmp/riptide-macos-<uid>/agent.sock`,
    /// staying safely within macOS's 104-byte `sockaddr_un.sun_path` limit regardless of username length.
    public static func defaultSocketPath() -> String {
        if let override = ProcessInfo.processInfo.environment["RIPTIDE_MACOS_DRIVER_SOCKET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return "/tmp/riptide-macos-\(getuid())/agent.sock"
    }

    public static func metadataPath(for socketPath: String) -> String {
        socketPath + ".json"
    }

    public static func lockPath(for socketPath: String) -> String {
        socketPath + ".lock"
    }

    /// Ensures the socket's parent directory exists with mode `0700` owned by `getuid()`.
    public static func ensureSecureDirectory(for socketPath: String) throws {
        let dir = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        var st = stat()
        if lstat(dir, &st) == 0 {
            if (st.st_mode & S_IFMT) != S_IFDIR {
                throw AgentIPCError.insecureDirectory(dir)
            }
            if st.st_uid != getuid() {
                throw AgentIPCError.insecureDirectory(dir)
            }
            _ = chmod(dir, 0o700)
            return
        }
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(dir, 0o700)
    }

    /// Locates the `RiptideMacOSDriver.app` bundle used for LaunchServices activation.
    public static func findAppBundle(
        executablePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let effectiveExe = executablePath ?? PermissionsChecker.currentExecutablePath()
        var candidates: [URL] = []

        if let envApp = environment["RIPTIDE_MACOS_DRIVER_APP"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envApp.isEmpty {
            candidates.append(URL(fileURLWithPath: envApp))
        }

        if !effectiveExe.isEmpty {
            let resolved = URL(fileURLWithPath: effectiveExe).resolvingSymlinksInPath()
            if let info = PermissionsChecker.enclosingAppBundle(forExecutablePath: resolved.path) {
                candidates.append(URL(fileURLWithPath: info.bundlePath))
            }
        }

        candidates.append(URL(fileURLWithPath: "/Applications/RiptideMacOSDriver.app"))
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/RiptideMacOSDriver.app")
        candidates.append(userApps)

        let cwdDist = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/RiptideMacOSDriver.app")
        candidates.append(cwdDist)

        let fm = FileManager.default
        for url in candidates {
            let exeURL = url.appendingPathComponent("Contents/MacOS/riptide-macos-driver")
            if fm.isExecutableFile(atPath: exeURL.path) {
                return url
            }
        }
        return nil
    }

    public static func readMetadata(socketPath: String = defaultSocketPath()) -> AgentMetadata? {
        let metaURL = URL(fileURLWithPath: metadataPath(for: socketPath))
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? JSONDecoder().decode(AgentMetadata.self, from: data)
    }

    /// Attempts a fast connect probe to verify whether a live agent is listening on `socketPath`.
    public static func canConnect(socketPath: String) -> Bool {
        guard let fd = try? connectSocket(path: socketPath) else {
            return false
        }
        Darwin.close(fd)
        return true
    }

    /// Stops any currently running agent associated with `socketPath`.
    public static func stopAgent(socketPath: String = defaultSocketPath()) {
        if let meta = readMetadata(socketPath: socketPath), meta.pid > 1 {
            _ = kill(meta.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline && canConnect(socketPath: socketPath) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        unlink(socketPath)
        unlink(metadataPath(for: socketPath))
    }

    /// Ensures the LaunchServices Aqua `RiptideMacOSDriver.app` agent is running and
    /// accepting connections on `socketPath`. Restarts stale versions/paths automatically.
    public static func ensureAgentRunning(
        socketPath: String = defaultSocketPath(),
        timeout: TimeInterval = 6.0
    ) throws -> URL {
        guard let appURL = findAppBundle() else {
            throw AgentIPCError.appBundleNotFound
        }
        let expectedBundle = appURL.standardizedFileURL.path

        if canConnect(socketPath: socketPath) {
            if let meta = readMetadata(socketPath: socketPath),
               meta.version == MCPServer.serverVersion,
               meta.bundlePath == expectedBundle {
                return appURL
            }
            // Stale binary version or different .app path — restart cleanly.
            stopAgent(socketPath: socketPath)
        } else {
            // Remove leftover stale socket file if nothing is listening.
            unlink(socketPath)
        }

        try ensureSecureDirectory(for: socketPath)

        // Launch via LaunchServices (`open -g -n`) so the helper runs directly inside
        // the user's Aqua GUI login session with RiptideMacOSDriver.app's own TCC trust
        // instead of inheriting terminal /usr/bin/login restrictions.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [
            "-g",
            "-n",
            appURL.path,
            "--args",
            "agent",
            "--socket",
            socketPath,
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if canConnect(socketPath: socketPath) {
                return appURL
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw AgentIPCError.agentStartTimeout(socketPath)
    }

    /// Connects to `socketPath` and performs a single JSON-RPC tool call over one newline frame.
    public static func callSingleTool(
        socketPath: String,
        toolName: String,
        arguments: [String: JSONValue] = [:]
    ) throws -> [String: JSONValue] {
        let fd = try connectSocket(path: socketPath)
        defer { Darwin.close(fd) }

        let req: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .int(1),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string(toolName),
                "arguments": .object(arguments),
            ]),
        ])
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        var reqData = try enc.encode(req)
        reqData.append(0x0A)
        try writeAll(fd: fd, data: reqData)
        _ = Darwin.shutdown(fd, SHUT_WR)

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n > 0 {
                response.append(buf, count: n)
                if response.contains(0x0A) {
                    break
                }
            } else if n == 0 {
                break
            } else if errno != EINTR {
                throw AgentIPCError.socketFailed("read", errno)
            }
        }

        let line = response.split(separator: 0x0A, maxSplits: 1).first.map { Data($0) } ?? response
        let decoded = try JSONDecoder().decode(JSONValue.self, from: line)
        guard let obj = decoded.objectValue else {
            throw AgentIPCError.invalidSocketPath("Malformed JSON-RPC response from agent")
        }
        return obj
    }

    /// Connects to `socketPath` and relays `stdin` -> `socket` and `socket` -> `stdout`
    /// byte-for-byte until EOF on either side.
    public static func bridgeStdio(socketPath: String) throws {
        _ = signal(SIGPIPE, SIG_IGN)
        let fd = try connectSocket(path: socketPath)

        // Pump stdin -> socket on a background thread; pump socket -> stdout on caller thread.
        let group = DispatchGroup()
        group.enter()
        let stdinThread = Thread {
            defer { group.leave() }
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = buf.withUnsafeMutableBytes { ptr in
                    Darwin.read(STDIN_FILENO, ptr.baseAddress, ptr.count)
                }
                if n > 0 {
                    do {
                        try writeAll(fd: fd, data: Data(buf[0..<n]))
                    } catch {
                        break
                    }
                } else if n == 0 {
                    _ = Darwin.shutdown(fd, SHUT_WR)
                    break
                } else if errno != EINTR {
                    break
                }
            }
        }
        stdinThread.qualityOfService = .userInitiated
        stdinThread.start()

        var outBuf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = outBuf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n > 0 {
                do {
                    try writeAll(fd: STDOUT_FILENO, data: Data(outBuf[0..<n]))
                } catch {
                    break
                }
            } else if n == 0 {
                break
            } else if errno != EINTR {
                break
            }
        }

        Darwin.close(fd)
        _ = group.wait(timeout: .now() + 0.5)
    }

    public static func connectSocket(path: String) throws -> Int32 {
        _ = signal(SIGPIPE, SIG_IGN)
        var addr = try makeSockAddr(path: path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AgentIPCError.socketFailed("socket", errno)
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw AgentIPCError.socketFailed("connect", err)
        }
        return fd
    }

    public static func makeSockAddr(path: String) throws -> sockaddr_un {
        let utf8 = Array(path.utf8CString)
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !path.isEmpty, utf8.count <= maxLen else {
            throw AgentIPCError.invalidSocketPath("\(path) (length \(utf8.count) exceeds \(maxLen))")
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            rawPtr.initializeMemory(as: UInt8.self, repeating: 0)
            utf8.withUnsafeBytes { src in
                if let dstBase = rawPtr.baseAddress, let srcBase = src.baseAddress {
                    memcpy(dstBase, srcBase, utf8.count)
                }
            }
        }
        return addr
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw AgentIPCError.socketFailed("write", errno)
                }
            }
        }
    }
}

/// Long-lived Unix domain socket MCP server hosted inside the Aqua `RiptideMacOSDriver.app`
/// helper process. Each client connection receives its own isolated `MCPServer` instance.
public final class AgentSocketServer: @unchecked Sendable {
    public let socketPath: String
    private let backend: any DriverBackend
    private var listenFD: Int32 = -1
    private var lockFD: Int32 = -1
    private let stateLock = NSLock()
    private var stopped = false

    public init(socketPath: String = AgentIPC.defaultSocketPath(), backend: any DriverBackend = LiveMacOSBackend()) {
        self.socketPath = socketPath
        self.backend = backend
    }

    /// Binds and starts listening synchronously so tests and callers know the socket
    /// is immediately ready before entering `acceptLoop()`.
    public func startListening() throws {
        _ = signal(SIGPIPE, SIG_IGN)
        try AgentIPC.ensureSecureDirectory(for: socketPath)

        // Acquire exclusive non-blocking flock so concurrent LaunchServices `open -n`
        // invocations cleanly yield to an already-healthy Aqua agent.
        let lockPath = AgentIPC.lockPath(for: socketPath)
        let lfd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lfd >= 0 else {
            throw AgentIPCError.socketFailed("open lock", errno)
        }
        if flock(lfd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            Darwin.close(lfd)
            throw AgentIPCError.socketFailed("flock", err)
        }
        lockFD = lfd

        unlink(socketPath)
        var addr = try AgentIPC.makeSockAddr(path: socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AgentIPCError.socketFailed("socket", errno)
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw AgentIPCError.socketFailed("bind", err)
        }
        _ = chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw AgentIPCError.socketFailed("listen", err)
        }

        listenFD = fd
        writeMetadata()
    }

    public func acceptLoop() async {
        while !isStopped() && listenFD >= 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let backend = self.backend
            Task.detached {
                await Self.handleClient(fd: clientFD, backend: backend)
            }
        }
    }

    public func stop() {
        stateLock.lock()
        stopped = true
        let lfd = listenFD
        listenFD = -1
        let ffd = lockFD
        lockFD = -1
        stateLock.unlock()

        if lfd >= 0 { Darwin.close(lfd) }
        unlink(socketPath)
        unlink(AgentIPC.metadataPath(for: socketPath))
        if ffd >= 0 {
            _ = flock(ffd, LOCK_UN)
            Darwin.close(ffd)
        }
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func writeMetadata() {
        let exe = PermissionsChecker.currentExecutablePath()
        let bundle = PermissionsChecker.enclosingAppBundle(forExecutablePath: exe)?.bundlePath ?? ""
        let meta = AgentMetadata(
            pid: getpid(),
            version: MCPServer.serverVersion,
            executablePath: exe,
            bundlePath: bundle,
            socketPath: socketPath,
            startedAt: ISO8601DateFormatter().string(from: Date())
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(meta) {
            try? data.write(to: URL(fileURLWithPath: AgentIPC.metadataPath(for: socketPath)), options: .atomic)
        }
    }

    private static func handleClient(fd: Int32, backend: any DriverBackend) async {
        defer { Darwin.close(fd) }
        let server = MCPServer(backend: backend)
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 65536)

        while true {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n > 0 {
                pending.append(buf, count: n)
                while let nlIndex = pending.firstIndex(of: 0x0A) {
                    let lineData = pending.subdata(in: 0..<nlIndex)
                    pending.removeSubrange(0...nlIndex)
                    guard let line = String(data: lineData, encoding: .utf8) else { continue }
                    if let reply = await server.handleLine(line) {
                        var out = Data(reply.utf8)
                        out.append(0x0A)
                        do {
                            try AgentIPC.writeAll(fd: fd, data: out)
                        } catch {
                            return
                        }
                    }
                }
            } else if n == 0 {
                if !pending.isEmpty, let line = String(data: pending, encoding: .utf8),
                   let reply = await server.handleLine(line) {
                    var out = Data(reply.utf8)
                    out.append(0x0A)
                    try? AgentIPC.writeAll(fd: fd, data: out)
                }
                break
            } else if errno != EINTR {
                break
            }
        }
        _ = try? await backend.stopRecording()
    }
}
