import Foundation
import HomelabCore

private let noPing = PingRunner(executor: MockExecutor(sshResult: .init(exitCode: 1, stdout: "")))
private let healthy = ExecResult(exitCode: 0, stdout: "HL_OS=linux\nHL_CORES=8\n")

func testReliability() throws {
    print("-- Process, concurrency, recovery and config reliability --")
    testProcessLimits()
    testConcurrentPolling()
    testReconnect()
    try testConfigAccess()
    try testConfigFailureAndReload()
}

private func testProcessLimits() {
    let executor = SystemCommandExecutor(maxExecSeconds: 5)
    let large = executor.run(["/bin/sh", "-c", """
        /bin/dd if=/dev/zero bs=65536 count=16 2>/dev/null
        /bin/dd if=/dev/zero bs=65536 count=16 1>&2 2>/dev/null
        printf END
        printf ERR >&2
        exit 7
        """])
    eq(large.exitCode, 7, "both pipes drain before exit")
    eq(large.stdout.utf8.count, 2 * 1_048_576 + "END\n[stderr]\nERR".utf8.count, "full output from both pipes")
    ok(large.stdout.hasSuffix("ERR"), "stderr retained on failure")
    eq(executor.run(["/bin/sh", "-c", "printf ok; printf noise >&2"]),
       ExecResult(exitCode: 0, stdout: "ok"), "stderr does not contaminate metrics")
    eq(executor.run(["/no/such/hld-command"]).exitCode, -1, "launch failure")
    let short = SystemCommandExecutor(maxExecSeconds: 0.3)
    for command in ["exec /bin/sleep 4", "exec 1>&- 2>&-; exec /bin/sleep 4",
                    "trap '' TERM; exec /bin/sleep 4"] {
        let start = DispatchTime.now()
        let result = short.run(["/bin/sh", "-c", command])
        eq(result.exitCode, 124, "timeout for \(command)")
        ok(DispatchTime.now() < start + 2, "timeout bounds process lifetime")
        ok(result.stdout.contains("[stderr]\ntimeout"), "timeout diagnostic")
    }
    eq(executor.run(["/bin/echo", "ready"]).stdout, "ready\n", "executor usable after timeout")
}

private final class LoadExecutor: CommandExecuting {
    let lock = NSLock()
    private var active = 0
    private var peak = 0
    private var targets: [String: Int] = [:]
    var measurements: (Int, Int, [String: Int]) { lock.withLock { (active, peak, targets) } }
    func run(_ argv: [String]) -> ExecResult {
        let target = argv[argv.count - 2]
        lock.withLock {
            active += 1
            peak = max(peak, active)
            targets[target, default: 0] += 1
        }
        defer { lock.withLock { active -= 1 } }
        usleep(3_000)
        if argv.last?.contains("query-gpu") == true {
            return ExecResult(exitCode: 0, stdout: "HL_GPU=GPU|100|50|25")
        }
        return healthy
    }
}

private func testConcurrentPolling() {
    var config = Config()
    config.maxConcurrent = 4
    config.hosts = (0..<100).map { HostConfig(name: "h\($0)", ssh: "u@h\($0)") }
    let ex = LoadExecutor()
    let poller = Poller(config: config, ssh: SshRunner(executor: ex), pinger: noPing,
                        gpuPanels: Set(config.hosts.map(\.name)))
    let group = DispatchGroup()
    for host in config.hosts {
        DispatchQueue.global().async(group: group) { poller.tick(host) }
    }
    guard group.wait(timeout: .now() + 10) == .success else {
        ok(false, "100 hosts complete without deadlock")
        return
    }
    let (active, peak, requests) = ex.measurements
    eq(active, 0, "no requests left")
    ok(peak > 1 && peak <= config.maxConcurrent, "parallel polling stays within max_concurrent", "peak \(peak)")
    eq(requests.count, 100, "all hosts reached")
    ok(requests.values.allSatisfy { $0 == 2 }, "one main and one GPU request per host")
    let snapshots = poller.allSnapshots()
    eq(snapshots.count, 100, "one snapshot per host")
    ok(snapshots.allSatisfy { $0.isOnline && $0.gpus?.count == 1 }, "100 independent snapshots")
}

private func testReconnect() {
    final class Scripted: CommandExecuting {
        var commands = [[String]]()
        var reply = healthy
        func run(_ argv: [String]) -> ExecResult {
            commands.append(argv)
            return reply
        }
    }
    let ex = Scripted()
    let h = HostConfig(name: "test", ssh: "u@alias:2222")
    let poller = Poller(config: Config(), ssh: SshRunner(executor: ex), pinger: noPing)
    let lost = ExecResult(exitCode: 255, stdout: "\n[stderr]\nConnection closed")
    let stale = ExecResult(exitCode: 255, stdout: "\n[stderr]\nControl socket connect failed")
    let sequence: [(ExecResult, HostStatus)] = [
        (healthy, .online), (lost, .pending), (healthy, .online),
        (stale, .pending), (lost, .offline), (lost, .offline), (healthy, .online),
        (ExecResult(exitCode: 124, stdout: ""), .pending), (healthy, .online)
    ]
    var updates = [HostStatus]()
    poller.onUpdate = { _, snapshot in updates.append(snapshot.status) }
    for (result, expected) in sequence {
        ex.reply = result
        let snap = poller.collectOnce(h)
        eq(snap.status, expected, "consecutive failures and recovery")
        eq(snap.cores, 8, "metrics survive missed polls")
        eq(poller.allSnapshots().first, snap, "aggregate matches current status")
    }
    eq(updates, sequence.map { $0.1 }, "exact status notifications")
    func socket(_ argv: [String]) -> String? {
        guard let i = argv.firstIndex(of: "-S") else { return nil }
        return argv[i + 1]
    }
    let sockets = Set(ex.commands.compactMap(socket))
    ok(sockets.count == 1 && sockets.first?.hasSuffix("-%C") == true, "stable socket across failures")
    let runner = SshRunner(executor: ex)
    for address in ["v@alias:2222", "u@alias:22", "u@other:2222"] {
        runner.run(HostConfig(name: h.name, ssh: address), timeout: 1, batch: "test")
    }
    eq(Set(ex.commands.compactMap(socket)).count, 4, "distinct user, port and alias sockets")
}

private func testConfigAccess() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appendingPathComponent("Мои серверы/active.yaml")
    var file = ConfigFile(path: url.path)
    _ = try file.load()
    eq(try file.urlForEditing().path, url.resolvingSymlinksInPath().path, "open custom config path")
    eq(try Config.load(from: url.path), Config(), "first open creates valid empty YAML")
    let custom = Data("# keep this comment\nhosts: []\n".utf8)
    try custom.write(to: url)
    _ = try file.urlForEditing()
    eq(try Data(contentsOf: url), custom, "opening does not replace external edits")
    let invalid = Data("hosts: [".utf8)
    try invalid.write(to: url)
    var repair = ConfigFile(path: url.path)
    ok((try? repair.load()) == nil, "invalid config fails to load")
    eq(try repair.urlForEditing(), file.url, "invalid config can be opened for repair")
    eq(try Data(contentsOf: url), invalid, "repair keeps original bytes")
    ok(!fm.fileExists(atPath: url.appendingPathExtension("bak").path), "opening does not rotate backups")
    try fm.removeItem(at: url)
    ok((try? file.urlForEditing()) == nil, "opening does not recreate deleted active config")
}

private func testConfigFailureAndReload() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let url = dir.appendingPathComponent("config.yaml")
    let backup = url.appendingPathExtension("bak")
    defer { try? fm.removeItem(at: dir) }
    var file = ConfigFile(path: url.path)
    var original = Config()
    original.hosts = [HostConfig(name: "old", ssh: "first"), HostConfig(name: "remove", ssh: "second")]
    try file.save(original)
    let bytes = try Data(contentsOf: url)
    var edited = Config()
    edited.hosts = [HostConfig(name: "renamed", ssh: "first")]
    try fm.createDirectory(at: backup, withIntermediateDirectories: false)
    ok((try? file.save(edited)) == nil, "backup failure aborts save")
    eq(try Data(contentsOf: url), bytes, "failed backup preserves source")
    try fm.removeItem(at: backup)
    if geteuid() != 0 {
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        ok((try? file.save(edited)) == nil, "read-only directory prevents save")
        eq(try Data(contentsOf: url), bytes, "permission error preserves source")
    }
    try file.save(edited)
    eq(try file.load(), edited, "retry after failure")
    for invalid in [Data([0xff, 0xfe]), Data("hosts:\n  - name: missing".utf8), Data("hosts: [".utf8)] {
        try invalid.write(to: url, options: .atomic)
        ok((try? file.load()) == nil, "corrupt reload rejected")
        ok((try? file.save(original)) == nil, "corrupt reload blocks overwrite")
        eq(try Data(contentsOf: backup), bytes, "backup intact")
    }
    try fm.removeItem(at: url)
    ok((try? file.load()) == nil, "unexpected deletion reported")
    ok((try? file.save(edited)) == nil, "stale config cannot recreate deleted file")
    try fm.copyItem(at: backup, to: url)
    eq(try file.load(), original, "manual restore from backup")

    final class InFlight: CommandExecuting {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        func run(_ argv: [String]) -> ExecResult {
            started.signal()
            _ = resume.wait(timeout: .now() + 5)
            return healthy
        }
    }
    let changed = DispatchSemaphore(value: 0)
    let watcher = ConfigWatcher(path: url.path, checkInterval: 0.02)
    watcher.onChange = { changed.signal() }
    watcher.start()
    defer { watcher.stop() }
    let ex = InFlight()
    let slots = Poller.Slots()
    let old = Poller(config: original, ssh: SshRunner(executor: ex), pinger: noPing, slots: slots)
    let late = DispatchSemaphore(value: 0)
    old.onUpdate = { _, _ in late.signal() }
    let done = DispatchGroup()
    for host in original.hosts {
        DispatchQueue.global().async(group: done) { old.tick(host) }
        ok(ex.started.wait(timeout: .now() + 2) == .success, "old request in flight")
    }
    defer { ex.resume.signal(); ex.resume.signal() }
    try Data(edited.yaml.utf8).write(to: url, options: .atomic)
    ok(changed.wait(timeout: .now() + 2) == .success, "atomic edit noticed during polling")
    let loaded = try file.load()
    eq(loaded, edited, "rename and removal reloaded")
    old.stop()
    let replacement = Poller(config: loaded, ssh: SshRunner(executor: MockExecutor(sshResult: healthy)),
                             pinger: noPing, slots: slots)
    for host in loaded.hosts { replacement.tick(host) }
    ex.resume.signal()
    ex.resume.signal()
    ok(done.wait(timeout: .now() + 2) == .success, "old requests finish")
    ok(late.wait(timeout: .now()) == .timedOut, "stopped poller discards late updates")
    eq(replacement.allSnapshots().map(\.host.name), ["renamed"], "only renamed host remains")
}

/// Вызывается только scripts/check_controlmaster.py в приватном временном каталоге.
func runLoopbackProbe() -> Int32 {
    guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[2]), port > 0 else { return 2 }
    struct IsolatedSSH: CommandExecuting {
        func run(_ argv: [String]) -> ExecResult {
            guard let index = argv.firstIndex(of: "-S"), argv[index + 1].hasSuffix("-%C") else {
                return ExecResult(exitCode: 2, stdout: "Expected ControlMaster")
            }
            var args = argv
            let dir = FileManager.default.currentDirectoryPath
            args[index + 1] = dir + "/" + (args[index + 1] as NSString).lastPathComponent
            args.insert(contentsOf: ["-F", "/dev/null", "-i", dir + "/client", "-o", "IdentitiesOnly=yes",
                                     "-o", "IdentityAgent=none", "-o", "StrictHostKeyChecking=yes",
                                     "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UserKnownHostsFile=" + dir + "/known"], at: 1)
            return SystemCommandExecutor(maxExecSeconds: 5).run(args)
        }
    }
    let h = HostConfig(name: "fixture", ssh: "fixture@127.0.0.1:\(port)")
    let result = SshRunner(executor: IsolatedSSH()).run(h, timeout: 2, batch: "echo HL_OS=linux")
    print(result.stdout)
    return result.exitCode == 0 && result.stdout.contains("HL_OS=linux") ? 0 : 1
}
