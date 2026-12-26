import Foundation
import CryptoKit
import Network

public struct ExecResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public init(exitCode: Int32, stdout: String) {
        self.exitCode = exitCode
        self.stdout = stdout
    }
}

public protocol CommandExecuting {
    func run(_ argv: [String]) -> ExecResult
}

/// Исполнитель системных команд через Process (ssh, ping и т.п.).
public struct SystemCommandExecutor: CommandExecuting {
    public init(maxExecSeconds: TimeInterval = 25) {
        self.maxExecSeconds = maxExecSeconds
    }

    /// Потолочный лимит на выполнение любой remote-команды. ConnectTimeout режет только
    /// TCP-фазу; без этого лимита зависшая команда блокировала бы очередь хоста и слот
    /// семафора навсегда.
    private let maxExecSeconds: TimeInterval

    public func run(_ argv: [String]) -> ExecResult {
        guard argv.count >= 1 else { return ExecResult(exitCode: -1, stdout: "") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let pipe = Pipe()
        let epipe = Pipe()
        p.standardOutput = pipe
        p.standardError = epipe

        do {
            try p.run()
        } catch {
            return ExecResult(exitCode: -1, stdout: "exec error: \(error)")
        }

        // Оба канала нужно читать до выхода процесса. EOF одного из них
        // не означает, что процесс завершился. Потомок может удерживать pipe.
        let handles = [pipe.fileHandleForReading, epipe.fileHandleForReading]
        defer { for handle in handles { try? handle.close() } }
        var descriptors = handles.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var buffers = [Data(), Data()]
        var chunk = [UInt8](repeating: 0, count: 32_768)
        let deadline = DispatchTime.now() + maxExecSeconds
        var timedOut = false
        while true {
            if DispatchTime.now() >= deadline {
                timedOut = true
                if p.isRunning {
                    p.terminate()
                    usleep(50_000)
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
                break
            }
            let running = p.isRunning
            let ready = poll(&descriptors, 2, running ? 20 : 0)
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 {
                if !running { break }
                continue
            }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                let count = read(descriptors[i].fd, &chunk, chunk.count)
                if count > 0 {
                    buffers[i].append(contentsOf: chunk.prefix(count))
                } else if count == 0 || errno != EINTR {
                    descriptors[i].fd = -1
                }
            }
            if descriptors.allSatisfy({ $0.fd == -1 }) && !p.isRunning { break }
        }
        p.waitUntilExit()
        var out = String(decoding: buffers[0], as: UTF8.self)
        if timedOut { return ExecResult(exitCode: 124, stdout: out + "\n[stderr]\ntimeout") }
        if p.terminationStatus != 0 && !buffers[1].isEmpty {
            out += "\n[stderr]\n" + String(decoding: buffers[1], as: UTF8.self)
        }
        return ExecResult(exitCode: p.terminationStatus, stdout: out)
    }
}

/// Обёртка ssh: запускает batch на хосте одной сессией, с таймаутом.
public struct SshRunner {
    public let executor: CommandExecuting
    private let reuse: Bool

    public init(executor: CommandExecuting = SystemCommandExecutor(), reuse: Bool = true) {
        self.executor = executor
        self.reuse = reuse
    }

    // %C различает конечные адреса, дополнительный хеш разделяет SSH-алиасы.
    // Путь короткий из-за ограничения длины Unix-сокета в macOS.
    private static func socketPath(_ destination: String) -> String? {
        let dir = "/private/tmp/hld-\(geteuid())"
        guard mkdir(dir, 0o700) == 0 || errno == EEXIST else { return nil }
        var info = stat()
        guard lstat(dir, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else { return nil }
        let id = SHA256.hash(data: Data(destination.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return "\(dir)/\(id)-%C"
    }

    @discardableResult
    public func run(_ host: HostConfig, timeout: Int, batch: String) -> ExecResult {
        guard Self.isValidTarget(host.ssh) else { return ExecResult(exitCode: -1, stdout: "Invalid SSH destination") }
        var argv = ["/usr/bin/ssh", "-n", "-T", "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=\(max(1, timeout))",
                    "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR"]
        if reuse, let path = Self.socketPath(host.ssh) {
            argv += ["-o", "ControlMaster=auto", "-o", "ControlPersist=60s", "-S", path,
                     "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2"]
        } else {
            argv += ["-o", "ControlMaster=no", "-S", "none"]
        }
        return executor.run(argv + Self.tail(for: host.ssh) + [batch])
    }

    public static func isValidTarget(_ destination: String) -> Bool {
        let target = split(destination).0
        let parts = target.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.last, !host.isEmpty, !host.hasPrefix("-") else { return false }
        func allowed(_ s: Substring, extra: String) -> Bool {
            !s.isEmpty && !s.hasPrefix("-") && s.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0))
            }
        }
        if parts.count == 2 && !allowed(parts[0], extra: "._-:+") { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            return allowed(host.dropFirst().dropLast(), extra: ":.") && IPv6Address(String(host.dropFirst().dropLast())) != nil
        }
        return host.contains(":") ? allowed(host, extra: ":.") && IPv6Address(String(host)) != nil : allowed(host, extra: "._-")
    }

    public static func tail(for destination: String) -> [String] {
        guard isValidTarget(destination) else { return [] }
        let (target, port) = split(destination)
        return (port.map { ["-p", String($0)] } ?? []) + [target.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")]
    }

    public static func shellCommand(_ destination: String) -> String? {
        let args = tail(for: destination)
        guard !args.isEmpty else { return nil }
        return "/usr/bin/ssh -o ServerAliveInterval=30 " + args.map { "'\($0)'" }.joined(separator: " ")
    }

    public static func split(_ ssh: String) -> (String, Int?) {
        let host = ssh.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        guard let c = host.lastIndex(of: ":"), host[..<c].hasSuffix("]") || !host[..<c].contains(":") else { return (ssh, nil) }
        let tail = host[host.index(after: c)...]
        guard tail.allSatisfy({ $0.isASCII && $0.isNumber }), let p = Int(tail), (1...65535).contains(p) else { return (ssh, nil) }
        return (String(ssh[..<c]), p)
    }
}

/// Задержка до хоста через системный ping.
public struct PingRunner {
    public let executor: CommandExecuting
    public let count: Int
    public let timeout: Int
    public init(executor: CommandExecuting = SystemCommandExecutor(), count: Int = 3, timeout: Int = 3) {
        self.executor = executor
        self.count = count
        self.timeout = timeout
    }

    public func latency(host: String) -> Double? {
        let r = executor.run(["/sbin/ping", "-t", "\(timeout)", "-c", "\(count)", host])
        guard r.exitCode == 0 else { return nil }
        guard let line = r.stdout.split(separator: "\n").last else { return nil }
        guard let eq = line.range(of: "=") else { return nil }
        let tail = line[eq.upperBound...]
        let firstSlash = tail.split(separator: "/")
        guard firstSlash.count >= 2, let avg = Double(firstSlash[1]) else { return nil }
        return avg
    }
}