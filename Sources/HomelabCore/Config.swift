import Foundation

public enum HostOS: String, Sendable {
    case linux, macos, unknown
}

public enum ThemeMode: String, Sendable {
    case system, light, dark
}

public struct Thresholds: Equatable, Sendable {
    public var warning: Int
    public var critical: Int
    public static let `default` = Thresholds(warning: 60, critical: 85)
}

public struct TagDef: Equatable, Sendable {
    public var name: String
    public var color: String
    public init(name: String, color: String) {
        self.name = name
        self.color = color
    }
}

/// Одна секция-группа в конфиге. `collapsed` — начальное состояние UI
/// (свёрнутая группа в поллере не опрашивается) и персистится в YAML.
public struct GroupDef: Equatable, Sendable {
    public var name: String
    public var collapsed: Bool
    public init(name: String, collapsed: Bool = false) {
        self.name = name
        self.collapsed = collapsed
    }
}

public struct HostConfig: Equatable, Sendable {
    public var name: String
    public var ssh: String
    /// Необязательное поле: секция-группа. Если пусто — хост попадёт в «Прочее».
    public var group: String?
    /// Необязательное поле: теги для фильтрации (описаны в блоке `tags`).
    public var tags: [String] = []
    public var pollInterval: Int?
    public var timeout: Int?

    public init() { name = ""; ssh = "" }

    public init(name: String, ssh: String, group: String? = nil,
                tags: [String] = [], pollInterval: Int? = nil, timeout: Int? = nil) {
        self.name = name
        self.ssh = ssh
        self.group = group
        self.tags = tags
        self.pollInterval = pollInterval
        self.timeout = timeout
    }

    /// Хост для ping: часть строки ssh до последнего '@' и до необязательного порта.
    public var pingHost: String {
        let t = SshRunner.tail(for: ssh).last ?? "" // user@host без :port
        if let at = t.lastIndex(of: "@") {
            return String(t[t.index(after: at)...])
        }
        return t
    }
}

public struct Config: Equatable, Sendable {
    public var pollInterval: Int = 5
    public var timeout: Int = 5
    public var offlineAfterMisses: Int = 2
    public var sshMultiplexing = true
    public var maxConcurrent: Int = 4
    public var theme: ThemeMode = .system
    public var thresholds: Thresholds = .default
    public var groups: [GroupDef] = []
    public var tags: [TagDef] = []
    public var hosts: [HostConfig] = []

    public init() {}

    /// Интервал опроса для конкретного хоста (переопределение) либо глобальный.
    public func interval(for host: HostConfig) -> Int {
        host.pollInterval ?? pollInterval
    }

    public func timeout(for host: HostConfig) -> Int {
        host.timeout ?? timeout
    }

    /// Имя синтетической группы для хоста без группы («Прочее»).
    public static let unknownGroupName = "Прочее"
    public var unknownGroupName: String { Self.unknownGroupName }

    public var groupsWithUngrouped: [String] {
        var g = groups.map { $0.name }
        if hosts.contains(where: { $0.group == nil || ($0.group ?? "").isEmpty }) {
            if !g.contains(unknownGroupName) { g.append(unknownGroupName) }
        }
        return g
    }

    /// Свернута ли группа (персистируемое состояние из конфига).
    public func isGroupCollapsed(_ name: String) -> Bool {
        groups.first { $0.name == name }?.collapsed ?? false
    }

    /// Имена групп, начально свёрнутых (из конфига).
    public var collapsedGroupNames: Set<String> {
        Set(groups.filter { $0.collapsed }.map { $0.name })
    }

    /// Сериализация конфига обратно в YAML — для сохранения изменений в файл.
    public var yaml: String {
        func quoted(_ value: String) -> String {
            // JSON-строки совместимы с двойными кавычками YAML.
            String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
        }
        var o = "# homelab-dashboard config\n"
        o += "poll_interval: \(pollInterval)\n"
        o += "timeout: \(timeout)\n"
        o += "offline_after_misses: \(offlineAfterMisses)\n"
        o += "max_concurrent: \(maxConcurrent)\n"
        o += "ssh_multiplexing: \(sshMultiplexing)\n"
        o += "theme: \(theme.rawValue)\n\n"
        o += "thresholds:\n  warning: \(thresholds.warning)\n  critical: \(thresholds.critical)\n\n"
        if !groups.isEmpty {
            o += "groups:\n"
            for g in groups {
                o += "  - name: \(quoted(g.name))\n"
                if g.collapsed { o += "    collapsed: true\n" }
            }
            o += "\n"
        }
        if !tags.isEmpty {
            o += "tags:\n"
            for t in tags { o += "  - { name: \(quoted(t.name)), color: \(quoted(t.color)) }\n" }
            o += "\n"
        }
        o += hosts.isEmpty ? "hosts: []\n" : "hosts:\n"
        for h in hosts {
            o += "  - name: \(quoted(h.name))\n    ssh: \(quoted(h.ssh))\n"
            if let g = h.group, !g.isEmpty { o += "    group: \(quoted(g))\n" }
            if !h.tags.isEmpty { o += "    tags: [\(h.tags.map(quoted).joined(separator: ", "))]\n" }
            if let p = h.pollInterval { o += "    poll_interval: \(p)\n" }
            if let t = h.timeout { o += "    timeout: \(t)\n" }
        }
        return o
    }
}

public enum ConfigError: Error, LocalizedError {
    case missingRequiredHostField(String, String)

    public var errorDescription: String? {
        switch self {
        case .missingRequiredHostField(let field, let host):
            return "Host \(host): обязательное поле '\(field)' отсутствует"
        }
    }
}

public extension Config {
    /// Стандартный путь к конфигу.
    /// Приоритет: env HOMELAB_CONFIG / аргумент, затем первый существующий из
    /// `~/Library/Application Support/homelab-dashboard/config.yaml` (каноничный
    /// macOS) и `~/.config/homelab-dashboard/config.yaml` (legacy); если нет ни
    /// одного — каноничный путь (Application Support).
    static func defaultPath() -> String {
        if let p = ProcessInfo.processInfo.environment["HOMELAB_CONFIG"], !p.isEmpty { return p }
        if let idx = CommandLine.arguments.firstIndex(of: "HOMELAB_CONFIG"), idx + 1 < CommandLine.arguments.count {
            let v = CommandLine.arguments[idx + 1]
            if !v.isEmpty { return v }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Application Support/homelab-dashboard/config.yaml").path,
            home.appendingPathComponent(".config/homelab-dashboard/config.yaml").path,
        ]
        let fm = FileManager.default
        for c in candidates where fm.fileExists(atPath: c) { return c }
        return candidates[0]
    }

    static func parse(_ yamlText: String) throws -> Config {
        let doc = try YamlMini.parseDocument(yamlText)
        let root = doc.map ?? [:]

        func require(_ valid: Bool, _ field: String) throws {
            if !valid { throw YamlMiniError.unexpected("некорректное значение или повтор — \(field)") }
        }
        try require(root["hosts"]?.array != nil || root["hosts"] == .null, "hosts")
        for key in ["groups", "tags"] where root[key] != nil {
            guard let entries = root[key]?.array else { throw YamlMiniError.unexpected(key) }
            var names = Set<String>()
            for entry in entries {
                let name = entry.map?["name"]?.string ?? ""
                try require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && names.insert(name).inserted, key)
                if let flag = entry.map?["collapsed"] { try require(flag.string.flatMap(Bool.init) != nil, "collapsed") }
                if let color = entry.map?["color"] { try require(color.string != nil, "color") }
            }
        }
        func validateTiming(_ map: [String: YVal]) throws {
            for key in ["poll_interval", "timeout", "max_concurrent"] where map[key] != nil {
                try require((Int(map[key]?.string ?? "") ?? 0) > 0, key)
            }
        }
        try validateTiming(root)
        var c = Config()
        if let flag = root["ssh_multiplexing"] {
            guard let enabled = flag.string.flatMap(Bool.init) else { throw YamlMiniError.unexpected("ssh_multiplexing") }
            c.sshMultiplexing = enabled
        }
        if let mode = root["theme"] { try require(mode.string.flatMap(ThemeMode.init(rawValue:)) != nil, "theme") }
        if let misses = root["offline_after_misses"] { try require(Int(misses.string ?? "") != nil, "offline_after_misses") }
        if let thresholds = root["thresholds"] {
            try require(thresholds.map != nil, "thresholds")
            for key in ["warning", "critical"] {
                if let v = thresholds.map?[key] { try require(Int(v.string ?? "") != nil, key) }
            }
        }
        c.pollInterval = root["poll_interval"]?.int ?? c.pollInterval
        c.timeout = root["timeout"]?.int ?? c.timeout
        // нижняя граница ≥1: 0/отрицательное из конфига не должно делать хост
        // offline мгновенно (0) или вечно (отрицательное).
        c.offlineAfterMisses = max(1, root["offline_after_misses"]?.int ?? c.offlineAfterMisses)
        c.maxConcurrent = root["max_concurrent"]?.int ?? c.maxConcurrent
        if let themeStr = root["theme"]?.string, let t = ThemeMode(rawValue: themeStr) { c.theme = t }

        if let th = root["thresholds"]?.map {
            c.thresholds.warning = th["warning"]?.int ?? c.thresholds.warning
            c.thresholds.critical = th["critical"]?.int ?? c.thresholds.critical
        }

        c.groups = root["groups"]?.array?.compactMap { v -> GroupDef? in
            guard let m = v.map, let n = m["name"]?.string else { return nil }
            return GroupDef(name: n, collapsed: m["collapsed"]?.bool ?? false)
        } ?? []
        c.tags = root["tags"]?.array?.compactMap { v -> TagDef? in
            guard let m = v.map, let n = m["name"]?.string else { return nil }
            return TagDef(name: n, color: m["color"]?.string ?? "gray")
        } ?? []

        if let hostsArr = root["hosts"]?.array {
            var names = Set<String>(), addresses = Set<String>()
            c.hosts = try hostsArr.compactMap { v -> HostConfig? in
                guard let m = v.map,
                      let name = m["name"]?.string,
                      let ssh = m["ssh"]?.string else {
                    let nm = v.map?["name"]?.string ?? "?"
                    throw ConfigError.missingRequiredHostField("name/ssh", nm)
                }
                try require(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && names.insert(name).inserted, "name")
                try require(SshRunner.isValidTarget(ssh) && addresses.insert(ssh).inserted, "ssh")
                try validateTiming(m)
                if let tags = m["tags"] { try require(tags.array?.count == tags.stringArray().count, "tags") }
                if let group = m["group"] { try require(group == .null || group.string != nil, "group") }
                var h = HostConfig(name: name, ssh: ssh)
                h.group = m["group"]?.string
                h.tags = m["tags"]?.stringArray() ?? []
                h.pollInterval = m["poll_interval"]?.int
                h.timeout = m["timeout"]?.int
                return h
            }
        }
        return c
    }

    static func load(from path: String) throws -> Config {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return try parse(text)
    }
}

/// Запись разрешена только поверх той версии, которую успешно прочитал интерфейс.
public struct ConfigFile {
    public let url: URL
    private var source: Data?

    public init(path: String) { url = URL(fileURLWithPath: path).resolvingSymlinksInPath() }

    private func read() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    public mutating func load() throws -> Config {
        guard let bytes = try read() else {
            if source != nil { throw YamlMiniError.unexpected("файл конфигурации удалён") }
            return Config()
        }
        guard let text = String(data: bytes, encoding: .utf8) else { throw YamlMiniError.unexpected("ожидается UTF-8") }
        let config = try Config.parse(text)
        source = bytes
        return config
    }

    // Временный файл доступен только владельцу с момента создания.
    private func writePrivate(_ data: Data, to destination: URL) throws {
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        if destination == url, try read() != source {
            throw YamlMiniError.unexpected("файл изменён во время записи")
        }
        guard rename(temp.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Существующий файл можно открыть для исправления даже при ошибке YAML.
    /// На первом запуске создаём шаблон. Удалённый после загрузки файл защищён save().
    public mutating func urlForEditing() throws -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try save(Config())
        }
        return url
    }

    public mutating func save(_ config: Config) throws {
        let text = config.yaml
        guard try Config.parse(text) == config else { throw YamlMiniError.unexpected("ошибка сериализации") }
        guard try read() == source else { throw YamlMiniError.unexpected("файл изменён или не удалось его прочитать") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let source { try writePrivate(source, to: url.appendingPathExtension("bak")) }
        let bytes = Data(text.utf8)
        try writePrivate(bytes, to: url)
        source = bytes
    }
}
