import AppKit
import SwiftUI

@MainActor enum AIExecutionPolicyChecks {
    static func run(at path:String)->Bool {
        let out = URL(fileURLWithPath:path)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("teum-execution-"+UUID().uuidString)
        var checks:[String:Bool] = [:]
        do {
            try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            defer {try? FileManager.default.removeItem(at:directory)}
            let initial:[String:Any] = ["conserve_below":20,"critical_below":5,"stop_at":0,"future_key":"preserved","streams":["codex":["conserve_below":0,"critical_below":0]]]
            try JSONSerialization.data(withJSONObject:initial).write(to:directory.appendingPathComponent("policy.json"))
            try AIExecutionPolicy.write(directory:directory,stream:nil,enabled:false)
            var policy = try AIExecutionPolicy.read(directory)
            checks["전체 끄기·기준과 확장 키 보존"] = !policy.enabled && policy.values["future_key"] as? String == "preserved" && policy.thresholds("claude").0 == 20
            let store = QuotaStore(directory:directory,ephemeral:true,bootstrapLegacy:false)
            store.prefs.streams = Stream.defaults
            Capture.render(SettingsView(store:store,initialTab:7),width:880,to:out.appendingPathComponent("settings-off.png"))
            try AIExecutionPolicy.write(directory:directory,stream:nil,enabled:true)
            try AIExecutionPolicy.write(directory:directory,stream:"codex",enabled:true)
            policy = try AIExecutionPolicy.read(directory)
            checks["다시 켜기·0 기준의 옛 정책 복구"] = policy.enabled && policy.enabled("codex") && policy.thresholds("codex").0 == 20 && policy.thresholds("codex").1 == 5
            Capture.render(SettingsView(store:store,initialTab:7),width:880,to:out.appendingPathComponent("settings-on.png"))
            Capture.render(AIExecutionSettings(directory:directory,streams:store.prefs.streams).padding(30).frame(width:645).background(Ink.ground).foregroundStyle(Ink.text).environment(\.colorScheme,.dark).toggleStyle(TeumSwitch()),width:645,to:out.appendingPathComponent("all-accounts.png"))
            try AIExecutionPolicy.write(directory:directory,stream:"claude",enabled:false)
            policy = try AIExecutionPolicy.read(directory)
            checks["계정별 토글 격리"] = !policy.enabled("claude") && policy.enabled("codex") && policy.thresholds("claude").0 == 20
        } catch {checks["오류: "+error.localizedDescription] = false}
        for (name,ok) in checks.sorted(by:{$0.key<$1.key}) {print("\(ok ? "PASS" : "FAIL") \(name)")}
        return !checks.isEmpty && checks.values.allSatisfy{$0}
    }
}
