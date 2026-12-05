import SwiftUI
import Foundation

struct AIExecutionPolicy {
    var values:[String:Any]
    var enabled:Bool {values["conserve_enabled"] as? Bool ?? true}
    func thresholds(_ id:String)->(Double,Double) {
        let stream = (values["streams"] as? [String:[String:Any]])?[id] ?? [:]
        return (stream["conserve_below"] as? Double ?? values["conserve_below"] as? Double ?? 20,
                stream["critical_below"] as? Double ?? values["critical_below"] as? Double ?? 5)
    }
    func enabled(_ id:String)->Bool {
        let stream = (values["streams"] as? [String:[String:Any]])?[id] ?? [:]
        return (stream["conserve_enabled"] as? Bool ?? true) && thresholds(id).0 > 0
    }
    static func read(_ directory:URL)throws->Self {
        let file = directory.appendingPathComponent("policy.json")
        guard FileManager.default.fileExists(atPath:file.path) else{return Self(values:[:])}
        guard let values = try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any] else {
            throw NSError(domain:"Teum",code:1,userInfo:[NSLocalizedDescriptionKey:"실행 정책 파일을 읽지 못했습니다."])
        }
        return Self(values:values)
    }
    static func write(directory:URL,stream:String?,enabled:Bool)throws {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/cli/teum_cli.py")
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/teum-cli")
        let script = FileManager.default.fileExists(atPath:bundled.path) ? bundled : local
        let process = Process();process.executableURL = URL(fileURLWithPath:"/usr/bin/env")
        var args = ["python3",script.path,"policy","set","--conserve-mode",enabled ? "on" : "off"]
        if let stream {
            args += ["--stream",stream]
            // Re-enable legacy policies that disabled saving by zeroing thresholds.
            let current = try read(directory)
            if enabled && current.thresholds(stream).0 == 0 {
                let stop = ((current.values["streams"] as? [String:[String:Any]])?[stream]?["stop_at"] as? Double) ?? current.values["stop_at"] as? Double ?? 0
                args += ["--conserve",String(max(20,stop)),"--critical",String(max(5,stop))]
            }
        }
        process.arguments = args
        var environment = ProcessInfo.processInfo.environment;environment["TEUM_DATA_DIR"] = directory.path
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe();process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile();process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain:"Teum",code:Int(process.terminationStatus),userInfo:[NSLocalizedDescriptionKey:String(data:data,encoding:.utf8) ?? "실행 정책을 저장하지 못했습니다."])
        }
    }
}

struct AIExecutionSettings:View {
    let directory:URL
    let streams:[Stream]
    var store:QuotaStore? = nil
    @State private var subtab:Int
    @State private var policy = AIExecutionPolicy(values:[:])
    @State private var error:String?
    @State private var saving = false
    init(directory:URL,streams:[Stream],store:QuotaStore? = nil,initialSubtab:Int = 1) {
        self.directory = directory;self.streams = streams;self.store = store
        _subtab = State(initialValue:store != nil ? initialSubtab : 0)
        _policy = State(initialValue:(try? AIExecutionPolicy.read(directory)) ?? AIExecutionPolicy(values:[:]))
    }
    var body:some View {
        VStack(alignment:.leading,spacing:22) {
            if store != nil {
                HStack(spacing:4) {
                    subtabButton("에이전트 분배", id: 1)
                    subtabButton("한도 · 절약", id: 0)
                }
                .padding(3)
                .background(Color.white.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
            }
            if subtab == 1, let store {
                AgentRoutingSettings(store:store,router:store.router)
            } else {
                quotaControls
            }
        }
    }
    private func subtabButton(_ title:String,id:Int)->some View {
        Button {withAnimation(Motion.feedback){subtab = id}} label:{
            Text(title).font(.system(size:11,weight:subtab == id ? .semibold : .regular))
                .padding(.horizontal,14).padding(.vertical,6)
                .background(subtab == id ? Color.white.opacity(0.14) : .clear,in:RoundedRectangle(cornerRadius:6))
                .foregroundStyle(subtab == id ? Ink.text : Ink.secondary)
        }.buttonStyle(TeumTogglePressStyle())
    }
    private var quotaControls:some View {
        VStack(alignment:.leading,spacing:26) {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text("동시 실행").font(.system(size:12,weight:.semibold))
                    Spacer()
                    Text("무제한").font(.system(size:13,weight:.semibold))
                }
                Text("모든 AI에서 동시에 실행하는 작업 수를 제한하지 않습니다. 절약·긴축 모드를 켜도 같습니다.")
                    .foregroundStyle(Ink.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Rectangle().fill(Ink.rule).frame(height:1)
            VStack(alignment:.leading,spacing:12) {
                Toggle("절약·긴축 모드 자동 적용",isOn:Binding(get:{policy.enabled},set:{save(nil,$0)}))
                    .font(.system(size:13,weight:.medium))
                Text("끄면 남은 사용량에 따른 모델·추론 강도·시작 간격 조절을 멈춥니다. 기준값은 보존되며, 다시 켜면 계정별 설정을 따릅니다.")
                    .foregroundStyle(Ink.secondary).fixedSize(horizontal:false,vertical:true)
            }
            VStack(alignment:.leading,spacing:14) {
                HStack {Text("계정별 절약·긴축 모드").font(.system(size:12,weight:.semibold));Spacer();Button("다시 확인"){reload()}.buttonStyle(TeumActionStyle())}
                ForEach(streams) {stream in
                    Toggle(isOn:Binding(get:{policy.enabled(stream.id)},set:{save(stream.id,$0)})) {
                        HStack(spacing:10) {
                            BrandMark(stream:stream,size:20)
                            Text(stream.name).font(.system(size:12,weight:.medium))
                            Spacer()
                            let limits = policy.thresholds(stream.id)
                            Text(limits.0 == 0 ? "자동 절약 꺼짐" : "절약 \(Int(limits.0))% · 긴축 \(Int(limits.1))%")
                                .font(.system(size:11)).foregroundStyle(Ink.secondary)
                        }
                    }.disabled(!policy.enabled || saving)
                }
            }
            if let error {Text(error).foregroundStyle(Ink.red).fixedSize(horizontal:false,vertical:true)}
            Text("한도 소진·사용량 미확인 시 새 작업의 실행 확인은 유지됩니다. 변경은 다음 작업·훅 확인부터 적용되며, 기존 세션에 전달된 지침을 소급해 지우지는 않습니다.")
                .font(.system(size:11)).foregroundStyle(Ink.secondary).fixedSize(horizontal:false,vertical:true)
        }.font(.system(size:12)).disabled(saving).onAppear{reload()}
    }
    private func reload() {
        do {policy = try AIExecutionPolicy.read(directory);error = nil}
        catch {self.error = error.localizedDescription}
    }
    private func save(_ stream:String?,_ enabled:Bool) {
        saving = true
        Task { @MainActor in
            do {
                try await Task.detached {try AIExecutionPolicy.write(directory:directory,stream:stream,enabled:enabled)}.value
                reload()
            } catch {self.error = error.localizedDescription}
            saving = false
        }
    }
}
