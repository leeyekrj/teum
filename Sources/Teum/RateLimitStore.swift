import CryptoKit
import Foundation

/// Persists per-stream HTTP 429 cooldowns across Teum.app and `teum-cli`
/// (`--collect-json`) so neither repeats calls during an active server window.
enum RateLimitStore {
    struct Entry: Codable, Equatable {
        var until: Date
        var consecutive: Int
        var tokenFingerprint: String?
    }

    private static let fileName = "rate-limits.json"
    private static let lock = NSLock()

    static func fileURL(directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// Short non-reversible token fingerprint to detect when a fresh OAuth
    /// token replaced an expired one in Keychain. Never stores any secret.
    static func fingerprint(_ token: String?) -> String? {
        guard let token, !token.isEmpty else { return nil }
        return SHA256.hash(data: Data(token.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func load(directory: URL) -> [String: Entry] {
        let url = fileURL(directory: directory)
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode([String: Entry].self, from: data)) ?? [:]
    }

    private static func save(_ entries: [String: Entry], directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let url = fileURL(directory: directory)
            try encoder.encode(entries).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {}
    }

    /// Returns an active cooldown if still in the future and matching the
    /// current credential fingerprint. If the user renewed the token in
    /// Terminal (new fingerprint), clears the stale cooldown once so the new
    /// token can be verified immediately.
    static func activeCooldown(for streamID: String, directory: URL, tokenFingerprint: String? = nil, now: Date = .now) -> Entry? {
        lock.withLock {
            var entries = load(directory: directory)
            guard let entry = entries[streamID] else { return nil }
            if entry.until <= now {
                // Keep the expired record so an immediate repeat 429 escalates
                // exponential backoff (5m -> 10m -> 20m -> 40m -> 60m) instead
                // of resetting `consecutive` back to 1. `clear()` deletes it on
                // the first successful fetch.
                return nil
            }
            if let recorded = entry.tokenFingerprint, let current = tokenFingerprint, recorded != current {
                entries.removeValue(forKey: streamID)
                save(entries, directory: directory)
                return nil
            }
            return entry
        }
    }

    /// Records a 429 rate-limit response using the server's `Retry-After` when
    /// present, otherwise exponential backoff (5m -> 10m -> 20m -> 40m -> 60m).
    @discardableResult
    static func record(for streamID: String, directory: URL, retryAfter: TimeInterval?, tokenFingerprint: String? = nil, now: Date = .now) -> Entry {
        lock.withLock {
            var entries = load(directory: directory)
            let prev = entries[streamID]
            let sameToken = prev?.tokenFingerprint == nil || tokenFingerprint == nil || prev?.tokenFingerprint == tokenFingerprint
            let recentStreak = prev.map { now.timeIntervalSince($0.until) <= 7200 } ?? false
            let consecutive = (sameToken && recentStreak) ? (prev?.consecutive ?? 0) + 1 : 1
            let factor = pow(2.0, Double(min(consecutive - 1, 4)))
            let expDelay = min(3600.0, 300.0 * factor)
            let delay: TimeInterval
            if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
                let clampedRetry = min(max(retryAfter, 60), 3600)
                delay = consecutive > 1 ? min(3600.0, max(clampedRetry, expDelay)) : clampedRetry
            } else {
                delay = expDelay
            }
            let entry = Entry(until: now.addingTimeInterval(delay), consecutive: consecutive, tokenFingerprint: tokenFingerprint)
            entries[streamID] = entry
            save(entries, directory: directory)
            return entry
        }
    }

    static func clear(for streamID: String, directory: URL) {
        lock.withLock {
            var entries = load(directory: directory)
            guard entries.removeValue(forKey: streamID) != nil else { return }
            save(entries, directory: directory)
        }
    }

    static func message(until: Date, now: Date = .now) -> String {
        let remaining = max(0, until.timeIntervalSince(now))
        let minutes = Int(ceil(remaining / 60))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "HH:mm"
        let clock = formatter.string(from: until)
        if minutes <= 1 {
            return "조회가 잠시 제한됐어요. 잠시 뒤(\(clock)) 다시 확인합니다."
        }
        return "조회가 잠시 제한됐어요. 약 \(minutes)분 뒤(\(clock)) 다시 확인합니다."
    }
}
