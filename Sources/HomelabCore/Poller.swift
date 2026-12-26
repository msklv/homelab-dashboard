import Foundation

/// Периодический сбор метрик по всем хостам поверх инъектируемых executor'ов.
public final class Poller {
    public typealias Update = (HostConfig, HostSnapshot) -> Void

    let config: Config
    private let ssh: SshRunner
    private let pinger: PingRunner
    public var onUpdate: Update?

    public let log: LogStore?

    private let lock = NSLock()
    private var states: [String: HostState] = [:]
    private var timers: [String: DispatchSourceTimer] = [:]
    // При hot-reload старые процессы ещё могут завершаться. Новый поллер
    // учитывает их при проверке лимита, даже если max_concurrent изменился.
    public final class Slots {
        private let condition = NSCondition()
        private var active = 0

        public init() {}

        fileprivate func acquire(limit: Int, timeout: TimeInterval, cancelled: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            condition.lock()
            defer { condition.unlock() }
            while active >= limit {
                if cancelled() || !condition.wait(until: deadline) { return false }
            }
            guard !cancelled() else { return false }
            active += 1
            return true
        }

        fileprivate func release() {
            condition.lock()
            active -= 1
            condition.broadcast()
            condition.unlock()
        }
    }

    private let slots: Slots
    private let slotTimeout: TimeInterval
    private var stopped = false
    private var isStopped: Bool { lock.withLock { stopped } }

    private func acquireSlot() -> Bool {
        slots.acquire(limit: max(1, config.maxConcurrent), timeout: slotTimeout) { isStopped }
    }

    private var running = false
    private var pausedHosts: Set<String> = []
    private var collapsedGroups: Set<String> = []
    /// Хосты с раскрытой GPU-панелью: их GPU-метрики опрашиваются дополнительным
    /// зондом в каждом тике. Пока панель закрыта — GPU не опрашивается никогда.
    private var gpuPanels: Set<String> = []
    /// Runtime-множество свёрнутых на время жизни поллера групп.
    public var collapsedGroupNames: Set<String> { lock.lock(); defer { lock.unlock() }; return collapsedGroups }

    private final class HostState {
        let lock = NSLock()
        var misses = 0
        var prev: SampleState?
        var last: HostSnapshot?
    }

    public init(config: Config, ssh: SshRunner? = nil, pinger: PingRunner = PingRunner(),
                log: LogStore? = nil, collapsedGroups: Set<String> = [], gpuPanels: Set<String> = [],
                slots: Slots = Slots(), slotTimeout: TimeInterval = 30) {
        self.config = config
        self.slotTimeout = slotTimeout
        self.ssh = ssh ?? SshRunner(reuse: config.sshMultiplexing)
        self.pinger = pinger
        self.log = log
        self.slots = slots
        self.collapsedGroups = collapsedGroups
        self.gpuPanels = gpuPanels
    }

    private func state(for name: String) -> HostState {
        lock.lock(); defer { lock.unlock() }
        if let s = states[name] { return s }
        let s = HostState()
        states[name] = s
        return s
    }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        stopped = false
        running = true
        lock.unlock()
        for host in config.hosts { schedule(host) }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        running = false
        stopped = true
        for (_, t) in timers { t.cancel() }
        timers.removeAll()
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Приостановленные хосты (по имени). Состояние рантайма, не персистится.
    public func isPaused(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pausedHosts.contains(name)
    }

    public func setPaused(_ host: HostConfig, _ paused: Bool) {
        lock.lock()
        if paused { pausedHosts.insert(host.name) } else { pausedHosts.remove(host.name) }
        lock.unlock()
        // при снятии паузы — один мгновенный опрос, НО не на вызывающем потоке
        // (вызов приходит из UI, блокирующий ssh завис бы на главном потоке)
        if !paused && !isPaused(host.name) { // снятие паузы
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.tick(host)
            }
        }
    }

    /// Группа, свёрнутая в UI (мониторинг её хостов приостановлен). Runtime,
    /// не персистится — стартовая свёрнутость приходит из конфига (init).
    public func isCollapsedGroup(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return collapsedGroups.contains(name)
    }

    /// Сворачивает/разворачивает группу. При разворачивании — мгновенный опрос
    /// хостов группы в фоне (не блокируя вызывающий поток).
    public func setGroupCollapsed(_ name: String, _ collapsed: Bool) {
        lock.lock()
        if collapsed { collapsedGroups.insert(name) } else { collapsedGroups.remove(name) }
        lock.unlock()
        if !collapsed {
            let hosts = config.hosts.filter { effectiveGroup($0) == name }
            guard !hosts.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                for h in hosts { self?.tick(h) }
            }
        }
    }

    private func schedule(_ host: HostConfig) {
        let q = DispatchQueue(label: "homelab.poller.\(host.name)")
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .seconds(max(1, config.interval(for: host))), leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.tick(host) }
        lock.lock(); defer { lock.unlock() }
        t.resume()
        guard running else { t.cancel(); return }
        timers[host.name] = t
    }

    /// Синхронный одиночный сбор метрики для хоста (используется и таймером, и тестами).
    @discardableResult
    public func collectOnce(_ host: HostConfig) -> HostSnapshot {
        guard acquireSlot() else {
            return snapshot(for: host.name) ?? HostSnapshot(host: host)
        }
        defer { slots.release() }

        let st = state(for: host.name)
        let timeout = config.timeout(for: host)
        let batch = CommandBatch.build(for: host)
        let res = ssh.run(host, timeout: timeout, batch: batch)
        guard !isStopped else { return snapshot(for: host.name) ?? HostSnapshot(host: host) }
        let ping = pinger.latency(host: host.pingHost)
        guard !isStopped else { return snapshot(for: host.name) ?? HostSnapshot(host: host) }

        st.lock.lock()
        if res.exitCode == 0,
           let ns = try? SampleEngine.apply(res.stdout, host: host, pingMs: ping, previous: st.prev) {
            let recovered = st.misses > 0
            st.misses = 0
            st.prev = ns
            st.last = ns.snapshot
            st.lock.unlock()
            if recovered { log?.log(.info, host.name, "Хост восстановлен") }
            onUpdate?(host, ns.snapshot)
            return ns.snapshot
        }

        st.misses += 1
        let misses = st.misses
        let offline = misses >= config.offlineAfterMisses
        var snap = st.last ?? HostSnapshot(host: host)
        snap.status = offline ? .offline : .pending
        snap.pingMs = ping
        snap.host = host
        st.last = snap
        st.lock.unlock()
        let detail = res.exitCode == 0 ? "Некорректный ответ мониторинга, сбой №\(misses)"
            : sshFailure(res, misses: misses, offline: offline)
        log?.log(offline ? .error : .warn, host.name, detail)
        onUpdate?(host, snap)
        return snap
    }

    private func sshFailure(_ res: ExecResult, misses: Int, offline: Bool) -> String {
        let snippet = res.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .drop(while: { $0 != "[stderr]" })
            .dropFirst()
            .first
        let detail = snippet.map(String.init) ?? ""
        let head = detail.count > 120 ? String(detail.prefix(120)) + "…" : detail
        let state = offline ? "offline (после \(misses) сбоев)" : "сбой №\(misses)"
        return "SSH \(state), exit \(res.exitCode)\(head.isEmpty ? "" : " — \(head)")"
    }

    /// Название группы хоста: пустой group (без группы) → «Прочее».
    private func effectiveGroup(_ host: HostConfig) -> String {
        let g = host.group ?? ""
        return g.isEmpty ? Config.unknownGroupName : g
    }

    // MARK: GPU-панель (ленивый опрос)

    /// Открыта ли GPU-панель хоста (её GPU-метрики опрашиваются).
    public func isGpuPanelOpen(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gpuPanels.contains(name)
    }

    /// Раскрытие/сворачивание GPU-панели. При раскрытии — мгновенный GPU-зонд в фоне;
    /// при сворачивании — кэш GPU-снимка сбрасывается, чтобы повторное раскрытие
    /// показывало только живые данные. Пока панель закрыта, GPU не опрашивается никогда.
    public func setGpuPanel(_ host: HostConfig, _ open: Bool) {
        lock.lock()
        if open { gpuPanels.insert(host.name) } else { gpuPanels.remove(host.name) }
        lock.unlock()
        if open {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self, self.isGpuPanelOpen(host.name) else { return }
                self.collectGpuOnce(host)
            }
        } else {
            // сброс кэша + публикация (UI сразу гасит панель)
            let st = state(for: host.name)
            st.lock.lock()
            var snap = st.last
            let changed = snap?.gpus != nil
            snap?.gpus = nil
            st.prev?.snapshot.gpus = nil
            if changed { st.last = snap }
            st.lock.unlock()
            if changed, let snap { onUpdate?(host, snap) }
        }
    }

    /// Одиночный GPU-зонд: вторая ssh-сессия с дешёвой gpuProbe-командой.
    /// Результат приклеивается к последнему снапшоту хоста (или к пустому, если
    /// основной опрос ещё не отработал). Ненулевой exit — тихо игнорируем:
    /// GPU-метрики не должны влиять на статус хоста.
    /// Пустой/частичный ответ НЕ обнуляет уже показанные значения (держим последние
    /// живые) — иначе панель схлопывается и нижний край карточки прыгает на каждом
    /// тике. Публикуем снапшот только если данные реально изменились.
    @discardableResult
    public func collectGpuOnce(_ host: HostConfig) -> [GpuInfo] {
        guard acquireSlot() else { return [] }
        defer { slots.release() }

        let probe = CommandBatch.gpuProbe(for: host)
        let res = ssh.run(host, timeout: config.timeout(for: host), batch: probe)
        guard !isStopped, res.exitCode == 0 else { return [] }
        let gpus = GpuParser.parse(res.stdout)

        let st = state(for: host.name)
        st.lock.lock()
        var snap = st.last ?? HostSnapshot(host: host)
        // «последние живые» берём и из st.last, и из st.prev — основной опрос
        // переносит gpus именно из prev, и после панельного зонда они могут
        // разъехаться, если prev не обновили (тогда панель гаснет на тик).
        let previous = snap.gpus ?? st.prev?.snapshot.gpus
        if !gpus.isEmpty {
            snap.gpus = gpus
        } else if previous == nil {
            // зонд ответил, но GPU не нашёл — фиксируем «данных нет» один раз
            snap.gpus = []
        } else {
            snap.gpus = previous
        }
        if st.prev != nil {
            st.prev?.snapshot.gpus = snap.gpus
        }
        let changed = snap.gpus != previous
        st.last = snap
        st.lock.unlock()
        if changed { onUpdate?(host, snap) }
        return gpus
    }

    public func tick(_ host: HostConfig) {
        if isPaused(host.name) { return }
        // свёрнутая группа: мониторинг карточек приостановлен
        if isCollapsedGroup(effectiveGroup(host)) { return }
        _ = collectOnce(host)
        // GPU-метрики — только пока панель карточки раскрыта кнопкой GPU
        if isGpuPanelOpen(host.name) { _ = collectGpuOnce(host) }
    }

    public func snapshot(for name: String) -> HostSnapshot? {
        let st: HostState? = {
            lock.lock(); defer { lock.unlock() }
            return states[name]
        }()
        guard let s = st else { return nil }
        s.lock.lock(); defer { s.lock.unlock() }
        return s.last
    }

    public func allSnapshots() -> [HostSnapshot] {
        lock.lock(); let st = Array(states.values); lock.unlock()
        return st.compactMap { s in
            s.lock.lock(); let last = s.last; s.lock.unlock()
            return last
        }
    }
}