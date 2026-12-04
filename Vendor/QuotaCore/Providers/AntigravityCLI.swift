import Foundation

// MARK: - The Antigravity CLI

/// The quota as the Antigravity CLI (`agy`) reports it, for people who use
/// the CLI without the app: `agy -p /usage --output-format json`, the
/// non-interactive report Google added in agy 1.1.11. It sends no prompt and
/// spends nothing; it is run in an empty folder of its own, so no project's
/// settings or tools come with it. Starting agy takes a few seconds, so a
/// reading is kept for five minutes.
public enum AntigravityCLI {
    static let maxAge: TimeInterval = 300

    public static func executable() -> String? {
        ToolRunner.locate("agy")
    }

    /// AGY can keep a profile login only in its dedicated keychain.
    public static func credentialStore(home: URL) -> URL? {
        let files = [".gemini/antigravity-cli/antigravity-oauth-token", "Library/Keychains/agy.keychain-db"]
        return files.map { home.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func accountEmail(home: URL = FileManager.default.homeDirectoryForCurrentUser, includeKeychain: Bool = false) -> String? {
        let tokenURL = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
        var data = try? Data(contentsOf: tokenURL)
        if data == nil, includeKeychain, home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL {
            let keychain = home.appendingPathComponent("Library/Keychains/agy.keychain-db")
            if FileManager.default.fileExists(atPath: keychain.path),
               let result = ToolRunner.run("/usr/bin/security", ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w", keychain.path], timeout: 10, environment: ["HOME": home.path]), result.status == 0 {
                let secret = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = "go-keyring-base64:"
                data = secret.hasPrefix(prefix) ? Data(base64Encoded: String(secret.dropFirst(prefix.count))) : Data(secret.utf8)
            }
        }
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = (object["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty
        else { return nil }
        return email
    }

    private static let cache = Cache()

    /// agy는 HOME 아래 키체인에 'antigravity' 항목을 저장하려고 `security`를 부른다.
    /// 프로필용 가짜 HOME에는 Library/Keychains가 없어 macOS가 55분마다
    /// "키체인 발견할 수 없음" 창을 사용자 화면에 띄웠고, 파일명이 `login.keychain-db`이면
    /// 재부팅 뒤 잠긴 상태에서 `SecKeychainUnlock -p ""`이 거부되어 암호 입력 창이 떴다.
    /// 호출마다 `<home>/Library/Keychains/agy.keychain-db`(및 호환용 `login.keychain-db` 심볼릭 링크)를
    /// 빈 암호·자동 잠금 해제로 준비하고 `unlock-keychain -p ""`까지 통과시켜 재부팅 뒤에도
    /// 암호 창이 뜨지 않게 보장한다.
    @discardableResult
    public static func ensureKeychain(home: URL) -> Bool {
        let real = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        guard home.standardizedFileURL.path != real else { return true }
        let fm = FileManager.default
        let dir = home.appendingPathComponent("Library/Keychains", isDirectory: true)
        let keychainFile = dir.appendingPathComponent("agy.keychain-db")
        let loginFile = dir.appendingPathComponent("login.keychain-db")
        let env = ["HOME": home.path]

        if fm.fileExists(atPath: keychainFile.path) {
            if !fm.fileExists(atPath: loginFile.path) {
                try? fm.createSymbolicLink(atPath: loginFile.path, withDestinationPath: keychainFile.lastPathComponent)
            }
            _ = ToolRunner.run("/usr/bin/security", ["list-keychains", "-d", "user", "-s", keychainFile.path], timeout: 20, environment: env)
            _ = ToolRunner.run("/usr/bin/security", ["default-keychain", "-d", "user", "-s", keychainFile.path], timeout: 20, environment: env)
            _ = ToolRunner.run("/usr/bin/security", ["set-keychain-settings", keychainFile.path], timeout: 20, environment: env)
            if let unlocked = ToolRunner.run(
                "/usr/bin/security", ["unlock-keychain", "-p", "", keychainFile.path], timeout: 20, environment: env),
               unlocked.status == 0 {
                seedKeychainTokenIfNeeded(home: home, keychainPath: keychainFile.path, env: env)
                return true
            }
        }

        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = ToolRunner.run("/usr/bin/security", ["delete-keychain", loginFile.path], timeout: 20, environment: env)
        _ = ToolRunner.run("/usr/bin/security", ["delete-keychain", keychainFile.path], timeout: 20, environment: env)
        try? fm.removeItem(at: loginFile)
        try? fm.removeItem(at: keychainFile)

        guard let created = ToolRunner.run(
            "/usr/bin/security", ["create-keychain", "-p", "", keychainFile.path], timeout: 20, environment: env),
              created.status == 0
        else { return false }
        _ = ToolRunner.run("/usr/bin/security", ["list-keychains", "-d", "user", "-s", keychainFile.path], timeout: 20, environment: env)
        _ = ToolRunner.run("/usr/bin/security", ["default-keychain", "-d", "user", "-s", keychainFile.path], timeout: 20, environment: env)
        _ = ToolRunner.run("/usr/bin/security", ["set-keychain-settings", keychainFile.path], timeout: 20, environment: env)
        try? fm.createSymbolicLink(atPath: loginFile.path, withDestinationPath: keychainFile.lastPathComponent)
        guard let unlocked = ToolRunner.run(
            "/usr/bin/security", ["unlock-keychain", "-p", "", keychainFile.path], timeout: 20, environment: env),
              unlocked.status == 0
        else { return false }
        seedKeychainTokenIfNeeded(home: home, keychainPath: keychainFile.path, env: env)
        return true
    }

    private static func seedKeychainTokenIfNeeded(home: URL, keychainPath: String, env: [String: String]) {
        if let existing = ToolRunner.run(
            "/usr/bin/security", ["find-generic-password", "-s", "gemini", "-a", "antigravity", keychainPath],
            timeout: 10, environment: env),
           existing.status == 0 {
            return
        }
        let tokenURL = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
        guard let raw = try? Data(contentsOf: tokenURL), !raw.isEmpty else { return }
        let trimmed = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let secret = "go-keyring-base64:" + Data(trimmed.utf8).base64EncodedString()
        _ = ToolRunner.run(
            "/usr/bin/security",
            ["add-generic-password", "-U", "-s", "gemini", "-a", "antigravity", "-w", secret, keychainPath],
            timeout: 10, environment: env)
    }

    /// The report, or nil when agy is missing, signed out, too old for the
    /// report, or does not answer within a minute and a half.
    public static func read(now: Date = .now, home: URL? = nil) async -> UsageSnapshot? {
        let cacheKey = home?.standardizedFileURL.path ?? ""
        if let cached = cache.reading(key: cacheKey, now: now) { return cached }
        guard let agy = executable() else { return nil }
        if let home, credentialStore(home: home) == nil { return nil }
        let effectiveHome = home ?? FileManager.default.homeDirectoryForCurrentUser
        // 키체인이 준비되지 않으면 agy가 사용자 화면에 경고창을 띄우므로 호출하지 않는다.
        if let home, !ensureKeychain(home: home) { return nil }
        let email = accountEmail(home: effectiveHome, includeKeychain: true)
        var baseEnv = home.map { ["HOME": $0.path] } ?? [:]
        // Never set SSH_CONNECTION here: agy switches to file-only token storage
        // when SSH_* is set and ignores macOS Keychain (breaking keychain-backed
        // profiles like ~/.agy-work). Browser popups are blocked by the PATH `open` shim.
        // For isolated profile homes backed by agy.keychain-db, also clear inherited SSH_*.
        if let home {
            let tokenFile = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
            if !FileManager.default.fileExists(atPath: tokenFile.path) {
                baseEnv["SSH_CONNECTION"] = ""
                baseEnv["SSH_CLIENT"] = ""
                baseEnv["SSH_TTY"] = ""
            }
        }
        let extraEnv = baseEnv
        let snapshot = await Task.detached { () -> UsageSnapshot? in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("QuotaBar-agy-\(UUID().uuidString)", isDirectory: true)
            let workDir = folder.appendingPathComponent("cwd", isDirectory: true)
            let shimBin = folder.appendingPathComponent("bin", isDirectory: true)
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: shimBin, withIntermediateDirectories: true)
            let openShim = shimBin.appendingPathComponent("open")
            try? Data("#!/bin/sh\nexit 0\n".utf8).write(to: openShim)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openShim.path)
            defer { try? FileManager.default.removeItem(at: folder) }
            var runEnv = extraEnv
            runEnv["PATH"] = shimBin.path
            guard let result = ToolRunner.run(
                agy, ["-p", "/usage", "--output-format", "json"], timeout: 90, in: workDir, environment: runEnv),
                  result.status == 0
            else { return nil }
            guard var parsed = try? parseReport(result.output) else { return nil }
            if parsed.account == nil { parsed.account = email }
            return parsed
        }.value
        if let snapshot { cache.store(snapshot, key: cacheKey, now: now) }
        return snapshot
    }

    /// `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":
    /// "Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.86,
    /// "reset_time":"2026-09-17T18:40:27Z"},{"window":"5h",…}]},{"name":
    /// "Claude and GPT models",…}]}}}` — the same groups the app's own quota
    /// summary has, so the card reads the same whichever one answered.
    static func parseReport(_ data: Data) throws -> UsageSnapshot {
        struct Bucket: Decodable {
            let id: String?
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?
            let disabled: Bool?
        }
        struct Group: Decodable {
            let name: String?
            let buckets: [Bucket]?
        }
        struct Usage: Decodable { let groups: [Group]? }
        struct Command: Decodable {
            let name: String?
            let data: Usage?
        }
        struct Report: Decodable {
            let status: String?
            let command: Command?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let report = try? decoder.decode(Report.self, from: data),
              report.status == "SUCCESS", report.command?.name == "usage"
        else { throw ProviderError.badResponse }
        var windows: [UsageWindow] = []
        for group in report.command?.data?.groups ?? [] {
            let scope = AntigravityLocal.groupName(group.name)
            let buckets = (group.buckets ?? []).compactMap { bucket -> (Int, Bucket)? in
                guard bucket.disabled != true, bucket.remainingFraction != nil,
                      let seconds = AntigravityLocal.windowSeconds(bucket.window ?? bucket.id)
                else { return nil }
                return (seconds, bucket)
            }
            for (seconds, bucket) in buckets.sorted(by: { $0.0 < $1.0 }) {
                let remaining = min(max(bucket.remainingFraction ?? 0, 0), 1)
                windows.append(UsageWindow(
                    title: "\(WindowTitle.forSeconds(seconds)) · \(scope)",
                    usedPercent: (1 - remaining) * 100,
                    resetsAt: LocalCredentials.parseFlexibleISO(bucket.resetTime),
                    windowSeconds: seconds,
                    scope: scope))
            }
        }
        guard !windows.isEmpty else { throw ProviderError.badResponse }
        return UsageSnapshot(windows: windows, source: "agy")
    }

    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (snapshot: UsageSnapshot, readAt: Date)] = [:]

        func reading(key: String = "", now: Date) -> UsageSnapshot? {
            lock.withLock {
                guard let last = entries[key], now.timeIntervalSince(last.readAt) < AntigravityCLI.maxAge else { return nil }
                // Reset checks must reach agy even within the five-minute TTL.
                // Even a new server response can lag the boundary. The caller's
                // bounded retry must ask again instead of reusing that response.
                guard !last.snapshot.windows.contains(where: { window in
                    guard let reset = window.resetsAt else { return false }
                    return reset <= now
                }) else { return nil }
                return last.snapshot
            }
        }

        func store(_ snapshot: UsageSnapshot, key: String = "", now: Date) {
            lock.withLock { entries[key] = (snapshot, now) }
        }
    }
}
