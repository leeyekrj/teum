import Foundation

/// 로컬 CLI 설정·캐시·토큰 기록에서 각 계정(Claude · Codex · AGY · Kiro)의
/// 실제 사용 가능한 모델 목록을 버전 하드코딩 없이 동적 수집합니다.
struct ModelOption: Identifiable, Hashable, Codable {
    var id: String
    var label: String
}

private struct ModelCatalogDiskCache: Codable {
    var fetchedAt: Double
    var agyAll: [ModelOption]
}

@MainActor final class LocalModelCatalog: ObservableObject {
    @Published private(set) var byStream: [String: [ModelOption]] = [:]
    @Published private(set) var loading = false

    private let directory: URL
    private let ephemeral: Bool
    private var agyCache: [ModelOption] = []
    private var lastLoadedAt: Date?

    private var cacheURL: URL { directory.appendingPathComponent("model-catalog-cache.json") }

    init(directory: URL, ephemeral: Bool = false) {
        self.directory = directory
        self.ephemeral = ephemeral
        if !ephemeral, let data = try? Data(contentsOf: directory.appendingPathComponent("model-catalog-cache.json")),
           let cached = try? JSONDecoder().decode(ModelCatalogDiskCache.self, from: data) {
            self.agyCache = cached.agyAll
            self.lastLoadedAt = Date(timeIntervalSince1970: cached.fetchedAt)
        }
    }

    func options(for stream: Stream) -> [ModelOption] {
        byStream[stream.id] ?? Self.fastOptions(for: stream, agyAll: agyCache, directory: directory, ephemeral: ephemeral)
    }

    func load(streams: [Stream], force: Bool = false) {
        // 1단계: 파일 기반 소스(Claude/Codex/Kiro + 캐시된 AGY) 즉시 반영
        var immediate: [String: [ModelOption]] = [:]
        for s in streams {
            immediate[s.id] = Self.fastOptions(for: s, agyAll: agyCache, directory: directory, ephemeral: ephemeral)
        }
        byStream = immediate

        guard !ephemeral else { return }
        let needsAGY = streams.contains { $0.source == "agy" }
        let fresh = lastLoadedAt.map { Date().timeIntervalSince($0) < 3600 } ?? false
        if !needsAGY || (!force && fresh && !agyCache.isEmpty) { return }

        loading = true
        let dir = directory
        Task {
            let fetched = await Task.detached(priority: .utility) { Self.fetchAGYModels() }.value
            if !fetched.isEmpty {
                self.agyCache = fetched
                self.lastLoadedAt = Date()
                let disk = ModelCatalogDiskCache(fetchedAt: Date().timeIntervalSince1970, agyAll: fetched)
                if let data = try? JSONEncoder().encode(disk) {
                    try? data.write(to: dir.appendingPathComponent("model-catalog-cache.json"), options: .atomic)
                }
            }
            var updated: [String: [ModelOption]] = [:]
            for s in streams {
                updated[s.id] = Self.fastOptions(for: s, agyAll: self.agyCache, directory: dir, ephemeral: false)
            }
            self.byStream = updated
            self.loading = false
        }
    }

    // MARK: - 파일 기반 즉시 수집

    nonisolated private static func fastOptions(for stream: Stream, agyAll: [ModelOption], directory: URL, ephemeral: Bool) -> [ModelOption] {
        var list: [ModelOption] = []
        var seen = Set<String>()
        func add(_ id: String, _ label: String? = nil) {
            let clean = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != "<synthetic>", seen.insert(clean).inserted else { return }
            list.append(ModelOption(id: clean, label: (label?.isEmpty == false ? label! : clean)))
        }

        let home = FileManager.default.homeDirectoryForCurrentUser

        switch stream.source {
        case "claude":
            // 공식 버전 없는 최신 별칭 우선
            add("opus", "opus (최신 Opus)")
            add("sonnet", "sonnet (최신 Sonnet)")
            add("haiku", "haiku (최신 Haiku)")
            add("fable", "fable (수동 전용)")
            if !ephemeral {
                let folder = stream.profile.isEmpty ? ".claude" : ".claude-\(stream.profile)"
                if let m = readJSONString(home.appendingPathComponent("\(folder)/settings.json"), key: "model") {
                    add(m, "\(m) (현재 설정)")
                }
                for m in recentHistoryModels(directory: directory, sourceKey: "claudeCode") {
                    add(m)
                }
            }

        case "codex":
            if !ephemeral {
                let folder = stream.profile.isEmpty ? ".codex" : ".codex-\(stream.profile)"
                let dirURL = home.appendingPathComponent(folder)
                if let m = readCodexConfigModel(dirURL.appendingPathComponent("config.toml")) {
                    add(m, "\(m) (현재 설정)")
                }
                for opt in readCodexModelsCache(dirURL.appendingPathComponent("models_cache.json")) {
                    add(opt.id, opt.label)
                }
                // 기본 .codex 캐시도 보조 참조
                if !stream.profile.isEmpty {
                    for opt in readCodexModelsCache(home.appendingPathComponent(".codex/models_cache.json")) {
                        add(opt.id, opt.label)
                    }
                }
                for m in recentHistoryModels(directory: directory, sourceKey: "codexCLI") {
                    add(m)
                }
            }

        case "agy":
            let isClaudeScope = stream.scope == "claude" || stream.id == "agy-claude"
            for opt in agyAll {
                let low = opt.id.lowercased()
                if isClaudeScope {
                    if low.contains("claude") || low.contains("gpt") { add(opt.id, opt.label) }
                } else {
                    if low.contains("gemini") { add(opt.id, opt.label) }
                }
            }
            if !ephemeral, let m = readJSONString(home.appendingPathComponent(".gemini/antigravity-cli/settings.json"), key: "model") {
                let low = m.lowercased()
                if (isClaudeScope && (low.contains("claude") || low.contains("gpt"))) || (!isClaudeScope && low.contains("gemini")) {
                    add(m, "\(m) (현재 설정)")
                }
            }

        case "kiro":
            add("auto", "auto (자동)")
            if !ephemeral {
                let cliJSON = home.appendingPathComponent(".kiro/settings/cli.json")
                if let data = try? Data(contentsOf: cliJSON),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let def = obj["chat.defaultModel"] as? String { add(def, "\(def) (현재 설정)") }
                    if let defs = obj["chat.modelDefaults"] as? [String: Any] {
                        for k in defs.keys.sorted() { add(k) }
                    }
                }
                let provJSON = home.appendingPathComponent(".kiro/crew/provider_models.json")
                if let data = try? Data(contentsOf: provJSON),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let acp = obj["acp"] as? [String] {
                    for m in acp { add(m) }
                }
            }

        default:
            break
        }
        return list
    }

    nonisolated private static func readJSONString(_ url: URL, key: String) -> String? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let val = obj[key] as? String else { return nil }
        return val.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func readCodexConfigModel(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("model") && t.contains("=") {
                let parts = t.split(separator: "=", maxSplits: 1)
                if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces) == "model" {
                    return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t"))
                }
            }
        }
        return nil
    }

    nonisolated private static func readCodexModelsCache(_ url: URL) -> [ModelOption] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { return [] }
        var out: [ModelOption] = []
        for m in models {
            guard let slug = m["slug"] as? String, !slug.isEmpty else { continue }
            let vis = (m["visibility"] as? String ?? "list").lowercased()
            if vis == "hide" { continue }
            let display = (m["display_name"] as? String).flatMap { $0.isEmpty ? nil : "\($0) (\(slug))" } ?? slug
            out.append(ModelOption(id: slug, label: display))
        }
        return out
    }

    nonisolated private static func recentHistoryModels(directory: URL, sourceKey: String) -> [String] {
        let url = directory.appendingPathComponent("token-history.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let archive = obj["archive"] as? [String: Any],
              let days = archive["days"] as? [String: [String: [String: Any]]] else { return [] }
        var counts: [String: Int] = [:]
        for dayKey in days.keys.sorted().suffix(21) {
            if let models = days[dayKey]?[sourceKey] {
                for m in models.keys where m != "<synthetic>" {
                    counts[m, default: 0] += 1
                }
            }
        }
        return counts.sorted { $0.value == $1.value ? $0.key > $1.key : $0.value > $1.value }.map(\.key)
    }

    nonisolated private static func fetchAGYModels() -> [ModelOption] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["models"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return []
        }
        let deadline = Date().addingTimeInterval(4.5)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning { proc.terminate(); return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var out: [ModelOption] = []
        for rawLine in text.split(separator: "\n") {
            let parts = rawLine.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let id = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, !id.contains(" ") else { continue }
            out.append(ModelOption(id: id, label: name.isEmpty ? id : name))
        }
        return out
    }
}
