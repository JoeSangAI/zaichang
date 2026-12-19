import Foundation
import CoreAudio
import Darwin

// Shared by 在场 and its small login item (来电提示). The login item never records:
// it only watches which apps hold the microphone and, on one click, asks 在场 to start.

enum CallPromptKind:String,CaseIterable {
    case phone,wechat,dingtalk
    var connectedText:String {
        switch self {case .phone:return "电话已接通";case .wechat:return "微信语音已接通";case .dingtalk:return "钉钉语音已接通"}
    }
}

/// What one audio process is doing, as CoreAudio reports it.
struct CallPromptObservation:Equatable {
    var bundleID:String?
    var executablePath:String?
    var input:Bool
    var output:Bool
}

enum CallPromptClassifier {
    /// 在场's own capture: while it holds the microphone, 在场 is already recording.
    static func isZaichang(_ item:CallPromptObservation)->Bool {
        let bundle=item.bundleID ?? "",path=item.executablePath ?? ""
        return bundle.hasPrefix("com.joesang.zaichang") || bundle.hasPrefix("com.joesang.meeting-assistant")
            || ["MeetingCapture","IntegratedCapture"].contains((path as NSString).lastPathComponent)
    }
    static func kind(_ item:CallPromptObservation)->CallPromptKind? {
        let bundle=item.bundleID ?? "",path=item.executablePath ?? ""
        let executable=(path as NSString).lastPathComponent
        if bundle.hasPrefix("com.tencent.xinWeChat") || path.contains("/WeChat.app/") {return .wechat}
        if bundle.hasPrefix("com.alibaba.DingTalk") || bundle.contains("com.dingtalk.") || path.contains("/DingTalk.app/") {return .dingtalk}
        // iPhone calls answered on the Mac (Continuity) run through FaceTime's call services.
        if bundle=="com.apple.FaceTime" || ["callservicesd","avconferenced"].contains(executable) {return .phone}
        return nil
    }
}

// Both processes re-check the same call at the handoff. These queries read
// process activity flags, never an audio buffer or the contents of a call.
enum CallPromptAudio {
    private static func address(_ selector:AudioObjectPropertySelector)->AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    }
    static func processObjects()->[AudioObjectID] {processObjectList() ?? []}
    /// nil when CoreAudio could not answer, as opposed to an empty list.
    static func processObjectList()->[AudioObjectID]? {
        var address=Self.address(kAudioHardwarePropertyProcessObjectList),size:UInt32=0
        let system=AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system,&address,0,nil,&size)==noErr else{return nil}
        guard size>0 else{return []}
        var objects=[AudioObjectID](repeating:0,count:Int(size)/MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system,&address,0,nil,&size,&objects)==noErr else{return nil}
        return Array(objects.prefix(Int(size)/MemoryLayout<AudioObjectID>.size))
    }
    static func snapshot()->[CallPromptObservation] {
        processObjects().compactMap { object in
            func flag(_ selector:AudioObjectPropertySelector)->Bool {
                var address=Self.address(selector),value:UInt32=0,size=UInt32(MemoryLayout<UInt32>.size)
                return AudioObjectGetPropertyData(object,&address,0,nil,&size,&value)==noErr && value != 0
            }
            let input=flag(kAudioProcessPropertyIsRunningInput),output=flag(kAudioProcessPropertyIsRunningOutput)
            guard input || output else{return nil}
            var address=Self.address(kAudioProcessPropertyPID),pid:pid_t=0,size=UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(object,&address,0,nil,&size,&pid)
            var bundle:Unmanaged<CFString>?;var bundleSize=UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            address=Self.address(kAudioProcessPropertyBundleID)
            let bundleID=AudioObjectGetPropertyData(object,&address,0,nil,&bundleSize,&bundle)==noErr ? bundle?.takeRetainedValue() as String?:nil
            var path=[CChar](repeating:0,count:4096)
            let executable=pid>0 && proc_pidpath(pid,&path,UInt32(path.count))>0 ? String(cString:path):nil
            return CallPromptObservation(bundleID:bundleID,executablePath:executable,input:input,output:output)
        }
    }
}

enum CallPromptAction:Equatable {
    case showConnected(CallPromptKind)
    case showEnded(CallPromptKind)
    case hide
    /// Look again at this time: a call must hold the microphone for a moment before it counts.
    case recheck(Date)
}

/// Pure state: which call is live, whether it was offered, whether recording was asked for.
struct CallPromptState {
    enum Card:Equatable {case connected(CallPromptKind),ended(CallPromptKind)}
    static let settle:TimeInterval=1.5
    var liveSince:[CallPromptKind:Date]=[:]
    var offered:Set<CallPromptKind>=[]
    var requested:Set<CallPromptKind>=[]
    var showing:Card?
    /// When a live call or 在场's recording was last seen to drop. Both blink off for a
    /// moment in a real call (seen 12-10 on WeChat), so a drop counts only once it lasts.
    var goneSince:[CallPromptKind:Date]=[:]
    var quietSince:Date?

    /// A call is live while its app both captures and plays audio. Holding to record a
    /// voice message captures without playing; a ringing call plays without capturing.
    /// A call app is ringing, in a call or playing sound: worth looking again soon.
    static func callAppActive(_ items:[CallPromptObservation])->Bool {
        items.contains{($0.input || $0.output) && CallPromptClassifier.kind($0) != nil}
    }
    static func live(_ items:[CallPromptObservation])->Set<CallPromptKind> {
        var input:Set<CallPromptKind>=[],output:Set<CallPromptKind>=[]
        for item in items {
            guard let kind=CallPromptClassifier.kind(item) else{continue}
            if item.input {input.insert(kind)}
            if item.output {output.insert(kind)}
        }
        return input.intersection(output)
    }
    static func zaichangRecording(_ items:[CallPromptObservation])->Bool {
        items.contains{CallPromptClassifier.isZaichang($0) && $0.input}
    }

    mutating func step(now:Date,observations:[CallPromptObservation])->[CallPromptAction] {
        let live=Self.live(observations),capturing=Self.zaichangRecording(observations)
        var actions:[CallPromptAction]=[]
        func show(_ card:Card) {
            showing=card
            switch card {case .connected(let kind):actions.append(.showConnected(kind));case .ended(let kind):actions.append(.showEnded(kind))}
        }
        func hide() {if showing != nil {showing=nil;actions.append(.hide)}}
        func later(_ date:Date) {actions.append(.recheck(date))}
        // 在场 counts as stopped only after its microphone has been quiet for a moment.
        if capturing {quietSince=nil} else if quietSince==nil {quietSince=now}
        let stopped = !capturing && now>=quietSince!.addingTimeInterval(Self.settle)
        if !capturing && !stopped {later(quietSince!.addingTimeInterval(Self.settle))}
        // A card about a recording that is no longer running, or an offer once 在场 records, is stale.
        if case .ended? = showing,stopped {hide()}
        if case .connected? = showing,capturing {hide()}
        for kind in CallPromptKind.allCases where liveSince[kind] != nil {
            if live.contains(kind) {goneSince[kind]=nil;continue}
            let gone=goneSince[kind] ?? now;goneSince[kind]=gone
            if now<gone.addingTimeInterval(Self.settle) {later(gone.addingTimeInterval(Self.settle));continue}
            liveSince[kind]=nil;goneSince[kind]=nil
            let wasRequested=requested.remove(kind) != nil
            offered.remove(kind)
            if showing == .connected(kind) {hide()}
            // Only offer to stop a recording this call started; 在场 itself never stops on its own.
            if wasRequested && !stopped {show(.ended(kind))}
        }
        for kind in CallPromptKind.allCases where live.contains(kind) {
            let since=liveSince[kind] ?? now;liveSince[kind]=since
            guard !offered.contains(kind) else{continue}
            if capturing {offered.insert(kind);continue}
            let due=since.addingTimeInterval(Self.settle)
            if now<due {later(due);continue}
            offered.insert(kind)
            if showing == nil {show(.connected(kind))}
        }
        // One recheck, the earliest.
        let dates=actions.compactMap{if case .recheck(let d)=$0 {return d};return nil}
        return actions.filter{if case .recheck=$0 {return false};return true}+(dates.min().map{[.recheck($0)]} ?? [])
    }
    mutating func dismissed() {showing=nil}
    mutating func didRequestRecording(_ kind:CallPromptKind) {requested.insert(kind);showing=nil}
}

/// One single-use handoff per click. The sentinel never starts a recording itself.
struct CallPromptRequest:Equatable {
    enum Action:String {case start,stop,cancel}
    var id:UUID
    var action:Action
    var kind:CallPromptKind
    var requestedAt:Date
    static func protocolBuild(_ appBuild:String)->String {appBuild+"-scoped-2"}
    static let maxAge:TimeInterval=15
    // Bound unattended retries to the lifetime of the action card. A call that
    // has already ended cannot grant permission to start a later recording.
    func isFresh(at now:Date)->Bool {
        let elapsed=now.timeIntervalSince(requestedAt)
        return elapsed >= -1 && elapsed <= Self.maxAge
    }
    func followup(_ action:Action)->Self {Self(action:action,kind:kind,id:id)}
    func targets(_ other:Self)->Bool {other.id==id && other.kind==kind}
    func mayStart(at now:Date,observations:[CallPromptObservation])->Bool {
        action == .start && isFresh(at:now) && CallPromptState.live(observations).contains(kind)
    }
    static let requestNotification=Notification.Name("com.joesang.zaichang.call-prompt.request")
    static let stateNotification=Notification.Name("com.joesang.zaichang.call-prompt.state")
    static let versionNotification=Notification.Name("com.joesang.zaichang.call-prompt.version")

    var json:[String:Any] {["id":id.uuidString,"action":action.rawValue,"kind":kind.rawValue,"requested_at":requestedAt.timeIntervalSince1970]}
    init(action:Action,kind:CallPromptKind,requestedAt:Date=Date(),id:UUID=UUID()) {self.id=id;self.action=action;self.kind=kind;self.requestedAt=requestedAt}
    init?(json:[String:Any]) {
        guard let raw=json["id"] as? String,let id=UUID(uuidString:raw),let action=(json["action"] as? String).flatMap(Action.init(rawValue:)),
              let kind=(json["kind"] as? String).flatMap(CallPromptKind.init(rawValue:)),
              let at=json["requested_at"] as? Double,at.isFinite else{return nil}
        self.init(action:action,kind:kind,requestedAt:Date(timeIntervalSince1970:at),id:id)
    }
    private static func handoffs(_ root:URL)->URL {
        root.appendingPathComponent("CallPromptRequests",isDirectory:true)
    }
    private func url(_ root:URL)->URL {
        Self.handoffs(root).appendingPathComponent(id.uuidString+".json")
    }
    func write(root:URL) throws {
        let directory=Self.handoffs(root)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard try directory.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else{
            throw CocoaError(.fileWriteNoPermission)
        }
        // A cancellation may replace its own undelivered start, never another call's.
        try JSONSerialization.data(withJSONObject:json).write(to:url(root),options:.atomic)
    }
    func revoked(in root:URL)->Bool {
        // A request already claimed by the main app has no file. A second
        // handoff with that same ID is a stop or cancellation.
        FileManager.default.fileExists(atPath:url(root).path)
    }
    static func consumeAll(root:URL,now:Date=Date())->[CallPromptRequest] {
        let directory=handoffs(root)
        guard let attributes=try? directory.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
              attributes.isDirectory==true,attributes.isSymbolicLink != true,
              let files=try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles]) else{return []}
        var requests:[Self]=[]
        for url in files where url.pathExtension=="json" {
            guard let id=UUID(uuidString:url.deletingPathExtension().lastPathComponent) else{continue}
            let claimed=directory.appendingPathComponent(".received-"+UUID().uuidString)
            guard (try? FileManager.default.moveItem(at:url,to:claimed)) != nil else{continue}
            defer {try? FileManager.default.removeItem(at:claimed)}
            guard let props=try? claimed.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                  props.isRegularFile==true,props.isSymbolicLink != true,(props.fileSize ?? Int.max)<4096,
                  let data=try? Data(contentsOf:claimed),let object=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let request=Self(json:object),request.id==id,request.isFresh(at:now) else{continue}
            requests.append(request)
        }
        return requests.sorted {
            if ($0.action == .start) != ($1.action == .start) {return $0.action != .start}
            return $0.requestedAt > $1.requestedAt
        }
    }
}
