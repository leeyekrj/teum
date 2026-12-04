import CryptoKit
import Foundation
import QuotaCore

enum CodexProfiles {
    /// Profiles are credential stores, rather than copies of the CLI binary.
    /// Symlinked stores are one profile; separate stores retain their identity.
    static func discover(home:URL = FileManager.default.homeDirectoryForCurrentUser)->[Stream] {
        let folders = (try? FileManager.default.contentsOfDirectory(at:home,includingPropertiesForKeys:nil)) ?? []
        let candidates = folders.filter{$0.lastPathComponent == ".codex" || $0.lastPathComponent.hasPrefix(".codex-")}.sorted {
            if $0.lastPathComponent == ".codex" {return true}
            if $1.lastPathComponent == ".codex" {return false}
            return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        var stores = Set<String>()
        return candidates.compactMap {folder in
            let auth = folder.appendingPathComponent("auth.json")
            guard FileManager.default.fileExists(atPath:auth.path),stores.insert(auth.resolvingSymlinksInPath().standardizedFileURL.path).inserted else{return nil}
            let profile = folder.lastPathComponent == ".codex" ? "" : String(folder.lastPathComponent.dropFirst(7))
            guard folder.lastPathComponent == ".codex" || !profile.isEmpty,profile != ".",profile != ".." else{return nil}
            let id = profile.isEmpty ? "codex" : "codex-"+profile
            if let known = Stream.defaults.first(where:{$0.id == id}) {return known}
            return Stream(id:id,name:"코덱스 "+profile,source:"codex",profile:profile)
        }
    }
    static func discoverAGY(home:URL = FileManager.default.homeDirectoryForCurrentUser)->[Stream] {
        let folders = (try? FileManager.default.contentsOfDirectory(at:home,includingPropertiesForKeys:nil)) ?? []
        let candidates = folders.filter{$0.lastPathComponent.hasPrefix(".agy-")}.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        var stores = Set<String>()
        let defaultToken = home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
        if FileManager.default.fileExists(atPath:defaultToken.path) {
            stores.insert(defaultToken.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        return candidates.compactMap {folder in
            let profile = String(folder.lastPathComponent.dropFirst(5))
            guard !profile.isEmpty,profile != ".",profile != ".." else{return nil}
            guard let token = AntigravityCLI.credentialStore(home:folder),stores.insert(token.resolvingSymlinksInPath().standardizedFileURL.path).inserted else{return nil}
            let email = AntigravityCLI.accountEmail(home:folder)
            let label = email?.split(separator:"@").first.map(String.init).flatMap{$0.isEmpty ? nil : $0} ?? profile
            return Stream(id:"agy-"+profile,name:"AGY "+label,source:"agy",profile:profile,scope:"gemini",warns:false)
        }
    }
    /// Claude Code keeps another organization's sign-in (a team seat on the
    /// same email) under its own CLAUDE_CONFIG_DIR, in a keychain item named
    /// after that folder: the first 8 hex of the SHA-256 of its path.
    static func claudeService(_ folder:URL)->String {
        let hash = SHA256.hash(data:Data(folder.path.utf8)).map{String(format:"%02x",$0)}.joined().prefix(8)
        return "Claude Code-credentials-\(hash)"
    }
    static func claudeLabel(_ profile:String)->String {profile == "team" ? "팀" : profile}
    /// `~/.claude-<name>` folders become rows only once Claude Code has signed
    /// in there. The keychain is asked for item names only, never a secret.
    static func discoverClaude(home:URL = FileManager.default.homeDirectoryForCurrentUser,services:[String]? = nil)->[Stream] {
        let folders = (try? FileManager.default.contentsOfDirectory(at:home,includingPropertiesForKeys:nil)) ?? []
        let signedIn = Set(services ?? LocalCredentials.claudeExtraServices())
        return folders.filter{$0.lastPathComponent.hasPrefix(".claude-")}.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }.compactMap {folder in
            var directory:ObjCBool = false
            guard FileManager.default.fileExists(atPath:folder.path,isDirectory:&directory),directory.boolValue else{return nil}
            let profile = String(folder.lastPathComponent.dropFirst(8))
            guard !profile.isEmpty,profile != ".",profile != "..",signedIn.contains(claudeService(folder)) else{return nil}
            return Stream(id:"claude-"+profile,name:"클로드 "+claudeLabel(profile),source:"claude",profile:profile)
        }
    }
    /// The plan name Claude Code saved with that folder's own sign-in. A team
    /// seat saves no display name and its rate tier reads like a personal plan
    /// ("Max 5x"), so the organization type names it instead.
    static func claudePlanDisplayName(_ folder:URL)->String? {
        guard let data = try? Data(contentsOf:folder.appendingPathComponent(".claude.json")),
              let root = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let account = root["oauthAccount"] as? [String:Any] else{return nil}
        if let name = (account["planDisplayName"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),!name.isEmpty {return name}
        switch account["organizationType"] as? String {
        case "claude_team": return "Team"
        case "claude_enterprise": return "Enterprise"
        default: return nil
        }
    }
    /// New Claude profiles go right after the last Claude row; others at the end, as before.
    static func merged(_ streams:[Stream],adding found:[Stream])->[Stream] {
        var result = streams
        for stream in found where !result.contains(where:{$0.id == stream.id}) {
            if stream.source == "claude",let last = result.lastIndex(where:{$0.source == "claude"}) {result.insert(stream,at:last+1)}
            else {result.append(stream)}
        }
        return result
    }
    static func initial(home:URL = FileManager.default.homeDirectoryForCurrentUser)->Preferences {
        var prefs = Preferences()
        let found = discover(home:home)
        let profiles = found.isEmpty ? [Stream.defaults[1]] : found
        prefs.streams.removeAll{$0.source == "codex"}
        prefs.streams.insert(contentsOf:profiles,at:min(1,prefs.streams.count))
        let agyProfiles = discoverAGY(home:home)
        if !agyProfiles.isEmpty {
            let insertAt = (prefs.streams.lastIndex(where:{$0.source == "agy"}) ?? (prefs.streams.count - 1)) + 1
            prefs.streams.insert(contentsOf:agyProfiles,at:min(insertAt,prefs.streams.count))
        }
        return prefs
    }
}
