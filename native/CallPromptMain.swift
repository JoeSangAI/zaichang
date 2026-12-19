import AppKit
import ServiceManagement

// 在场's side of 来电提示. The login item (Contents/Library/LoginItems/在场来电提示.app) asks;
// 在场 starts or finishes a recording exactly as its own buttons would.

enum CallPromptMain {
    static let enabledKey="CallPromptEnabled"
    static let appName="在场来电提示.app"
    static var observing=false
    static var sentinelBundleID:String {(Bundle.main.bundleIdentifier ?? "com.joesang.zaichang.standalone")+".call-prompt"}
    static var sentinelURL:URL {Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems").appendingPathComponent(appName)}
    static var build:String {CallPromptRequest.protocolBuild(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "")}
    /// Notifications are system-wide; a test copy of 在场 must not steer the installed one.
    static var channel:String {sentinelBundleID}
    static var service:SMAppService {SMAppService.loginItem(identifier:sentinelBundleID)}
}


/// The token outlives a short permission prompt but never changes owner.
/// A stop card has to match both this click and the actual worker/session.
final class CallPromptLaunch {
    let request:CallPromptRequest
    var requestedSave=false,requestedNewDocument=false,starting=false,warned=false
    var saveBlocked=false
    var incoming:CallPromptCapture?
    var nextCheck:DispatchWorkItem?
    var submitted:TimeInterval?
    private var stages=[String:Int]()
    func sent(to id:UUID) {
        worker=id
        submitted=ProcessInfo.processInfo.systemUptime
        note("worker")
    }
    func expired(at now:Date,uptime:TimeInterval)->Bool {
        guard let submitted else{return !request.isFresh(at:now)}
        return uptime-submitted >= CallPromptRequest.maxAge
    }
    var startupExpired:Bool {expired(at:Date(),uptime:ProcessInfo.processInfo.systemUptime)}
    var worker:UUID?
    var session:String?
    var callTracks=Set<String>()
    var callAudioReady:Bool {!callTracks.isEmpty}
    var awaitingStart:Bool {session==nil}
    init(_ request:CallPromptRequest) {self.request=request}
    func owns(worker:UUID,session:String?)->Bool {
        self.worker==worker && self.session != nil && self.session==session
    }
    private static let journal=DispatchQueue(label:"zaichang.call.startTiming",qos:.utility)
    /// The existing health check only knows these public states. Save/attach
    /// milestones never replace a confirmed first frame or its elapsed time.
    func timing(_ stage:String,at now:Date)->[String:Any] {
        let ms=Int(max(0,now.timeIntervalSince(request.requestedAt))*1000)
        stages[stage]=min(stages[stage] ?? ms,ms)
        let state:String
        if stage=="failed" || stage=="cancelled" {state=stage}
        else if stages["capturing"] != nil {state="capturing"}
        else {state=stage=="received" ? "received":"starting"}
        return ["schema":1,"requested_at":request.requestedAt.timeIntervalSince1970,
                "stage":state,"elapsed_ms":state=="capturing" ? (stages["capturing"] ?? ms):ms,
                "stages_ms":stages]
    }
    /// Only the most recent timing, never caller, audio, transcript or session.
    @discardableResult func note(_ stage:String,at now:Date=Date())->Double {
        let timing=timing(stage,at:now)
        let elapsed=Double(timing["elapsed_ms"] as? Int ?? 0)/1000
        guard !Credential.offline else{return elapsed}
        let url=RuntimeConfiguration.dataRoot().appendingPathComponent("call-prompt-timing.json")
        Self.journal.async {
            try? JSONSerialization.data(withJSONObject:timing).write(to:url,options:.atomic)
        }
        return elapsed
    }
}


/// A new worker owns a new journal immediately. While the old document saves,
/// retain only the worker's normal UI stream, never PCM or a second transcript.
/// The pipe reader stays the same across transfer, including a partial JSON line.
final class CallPromptCapture {
    let generation=UUID()
    let previousID:String
    let localOnly:Bool
    let credentialJob=CacheReadJob()
    var key:String?
    var process:Process?
    var input:FileHandle?
    var exitReceived=false,eofReceived=false,stopping=false
    var session:String?
    var error:String?
    var firstFrame:Date?
    private let lock=NSLock()
    private var bytes=Data()
    private var inspected=0
    private var queued=false,attached=false,overflowed=false
    private(set) var skippedPreview=false

    init(previousID:String,localOnly:Bool) {self.previousID=previousID;self.localOnly=localOnly}
    func hold(_ data:Data,observe:@escaping()->Void)->Bool {
        lock.lock();defer{lock.unlock()}
        guard !attached else{return false}
        if !overflowed {bytes.append(data)}
        if bytes.count>4_000_000 {
            // During a long disk stall, trim *already inspected* live previews
            // at line boundaries. Keep the initial acknowledgement, recent
            // events and partial line. Original data stays in the worker journal.
            if let head=bytes[128_000...].firstIndex(of:10),
               let tail=bytes[2_000_000...].firstIndex(of:10),head<tail,tail<inspected {
                bytes.removeSubrange((head+1)..<(tail+1));inspected-=tail-head
                skippedPreview=true
            } else {overflowed=true}
        }
        if !queued {queued=true;DispatchQueue.main.async(execute:observe)}
        return true
    }
    func inspect(_ event:([String:Any])->Void) {
        lock.lock()
        queued=false
        let over=overflowed
        let end=bytes[inspected...].lastIndex(of:10).map{$0+1} ?? inspected
        let rows=bytes[inspected..<end]
        inspected=end
        lock.unlock()
        if over {error="界面未能接管新录音，已录内容保留";return}
        for row in rows.split(separator:10) {
            guard let message=(try? JSONSerialization.jsonObject(with:Data(row))) as? [String:Any] else{continue}
            event(message)
        }
    }
    /// Under the owner's generation lock. Bytes after this fence use its normal live reader.
    func transfer()->Data {
        lock.lock();defer{lock.unlock()}
        attached=true;let saved=bytes;bytes=Data();inspected=0
        return saved
    }
    func finish() {
        credentialJob.cancel();key=nil
        guard !stopping else{return}
        stopping=true
        guard let process,process.isRunning else{return}
        if !localOnly,let input,let session,let data=try? JSONSerialization.data(withJSONObject:
            ["operation":"recording_control","action":"finish","session":session]) {
            do {try input.write(contentsOf:data+Data([10]));return} catch {}
        }
        process.interrupt()
    }
}

extension Delegate {
    var callPromptAvailable:Bool {!mock && !Credential.offline && FileManager.default.fileExists(atPath:CallPromptMain.sentinelURL.path)}
    var callPromptEnabled:Bool {UserDefaults.standard.bool(forKey:CallPromptMain.enabledKey)}
    private var testingCall:Bool {Credential.offline && previewRenderOnly && startupWorkerFixture != nil && callPromptActivityFixture != nil}
    private var mayUseCallPrompt:Bool {testingCall || (callPromptAvailable && callPromptEnabled)}
    private func callActivity()->[CallPromptObservation] {
        if Credential.offline {return testingCall ? (callPromptActivityFixture?() ?? []):[]}
        return CallPromptAudio.snapshot()
    }
    var callPromptStateText:String {
        guard callPromptEnabled else{return "接通电话、微信、钉钉语音时不提示"}
        return CallPromptMain.service.status == .requiresApproval ? "请在系统设置 › 登录项里允许「在场」" : "接通电话、微信、钉钉语音时提示录音"
    }
    var callPromptButtonTitle:String {callPromptEnabled ? "关闭" : "打开"}

    func configureCallPrompt() {
        guard callPromptAvailable,NSApp.delegate === self,!CallPromptMain.observing else{return}
        CallPromptMain.observing=true
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(callPromptRequestArrived(_:)),
                                                            name:CallPromptRequest.requestNotification,object:CallPromptMain.channel)
        if callPromptEnabled {launchCallPromptSentinel(replacingOlder:true)}
        // A click that launched 在场 left its request on disk. Start before the library reopens the
        // last meeting: a recording in progress keeps that from happening.
        handleCallPromptRequest()
    }
    @objc func toggleCallPrompt() {
        let enable = !callPromptEnabled
        UserDefaults.standard.set(enable,forKey:CallPromptMain.enabledKey)
        if enable {
            try? CallPromptMain.service.register()
            launchCallPromptSentinel(replacingOlder:false)
        } else {
            try? CallPromptMain.service.unregister()
            stopCallPromptSentinel()
        }
        refreshCallPromptRow()
    }
    func refreshCallPromptRow() {
        guard let content=sheet?.contentView else{return}
        for view in content.subviews {
            if view.identifier?.rawValue=="settings-call-prompt-state",let field=view as? NSTextField {field.stringValue=callPromptStateText}
            if view.identifier?.rawValue=="settings-call-prompt",let button=view as? NSButton {button.title=callPromptButtonTitle}
        }
    }
    func launchCallPromptSentinel(replacingOlder:Bool) {
        if CallPromptMain.service.status == .notRegistered {try? CallPromptMain.service.register()}
        // An update replaces the bundle under a running login item; the old one quits on hearing the new build.
        if replacingOlder {postCallPrompt(CallPromptRequest.versionNotification,object:CallPromptMain.channel+"|"+CallPromptMain.build)}
        DispatchQueue.main.asyncAfter(deadline:.now()+(replacingOlder ? 1.5:0)) {
            guard NSRunningApplication.runningApplications(withBundleIdentifier:CallPromptMain.sentinelBundleID).isEmpty else{return}
            let configuration=NSWorkspace.OpenConfiguration();configuration.activates=false;configuration.addsToRecentItems=false
            NSWorkspace.shared.openApplication(at:CallPromptMain.sentinelURL,configuration:configuration){_,_ in}
        }
    }
    func stopCallPromptSentinel() {
        postCallPrompt(CallPromptRequest.versionNotification,object:CallPromptMain.channel+"|off")
    }
    func postCallPrompt(_ name:Notification.Name,object:String,text:String?=nil) {
        DistributedNotificationCenter.default().postNotificationName(name,object:object,userInfo:text.map{["text":$0]},deliverImmediately:true)
    }
    private func notifyCall(_ request:CallPromptRequest,_ text:String,recording:Bool=false) {
        guard !Credential.offline else{return}
        DistributedNotificationCenter.default().postNotificationName(CallPromptRequest.stateNotification,
            object:CallPromptMain.channel,userInfo:["id":request.id.uuidString,"text":text,"recording":recording],
            deliverImmediately:true)
    }

    @objc func callPromptRequestArrived(_ note:Notification) {handleCallPromptRequest()}
    func handleCallPromptRequest() {
        guard NSApp.delegate === self,!quitting else{return}
        for request in CallPromptRequest.consumeAll(root:RuntimeConfiguration.dataRoot()) {performCallAction(request)}
    }
    func performCallAction(_ request:CallPromptRequest) {
        guard !quitting,testingCall || (NSApp.delegate === self && callPromptAvailable) else{return}
        switch request.action {
        case .start:
            guard mayUseCallPrompt,request.isFresh(at:Date()) else{return}
            if phase.phase == .recording || callLaunch?.incoming?.session != nil {notifyCall(request,"在场已在录音",recording:true);return}
            if phase.phase == .connecting || callLaunch?.awaitingStart==true {
                notifyCall(request,"正在启动，尚未确认收音");return
            }
            let launch=CallPromptLaunch(request)
            callLaunch=launch
            launch.note("received")
            startCallRecording(launch)
        case .cancel,.stop:
            guard let launch=callLaunch,request.targets(launch.request) else{return}
            if let incoming=launch.incoming,incoming.session != nil {
                if request.action == .stop {cancelOrFinishPendingCall()}
                return
            }
            if launch.owns(worker:workerGeneration,session:activeSession),
               [.recording,.paused].contains(phase.phase) {
                // A call ending is never permission to stop an actual recording.
                if request.action == .stop {callLaunch=nil;finishRecording()}
            } else if launch.awaitingStart {abandonCall(launch,"通话已结束，未开始录音",cancelled:true)}
        }
    }

    private func abandonCall(_ launch:CallPromptLaunch,_ message:String,cancelled:Bool=false) {
        guard callLaunch === launch,launch.awaitingStart else{return}
        launch.nextCheck?.cancel()
        launch.incoming?.finish()
        callLaunch=nil
        // Never cancel unrelated worker, manual recording, or previous save.
        if launch.starting && phase.phase == .connecting &&
           ((launch.worker==nil && credentialReadJob.waiting) || launch.worker==workerGeneration) {
            end()
        }
        if launch.incoming != nil {diagnostic.stringValue=message;updateUI()}
        launch.note(cancelled ? "cancelled":"failed")
        notifyCall(launch.request,message)
    }

    /// The old document keeps its save barrier. The new recorder only needs the
    /// previous capture device to be released, never the old transcript or title.
    func drivePendingCall() {
        guard let launch=callLaunch,launch.awaitingStart,!launch.starting else{return}
        startCallRecording(launch)
    }
    /// A failed write belongs to the previous document. Never turn it into
    /// a second attempt at capture, a discarded edit or a stopped new call.
    func blockCallDocumentSwitch() {
        guard let launch=callLaunch,let incoming=launch.incoming,launch.worker==incoming.generation,
              incoming.previousID==currentCacheID else{return}
        launch.saveBlocked=true
        launch.nextCheck?.cancel();launch.nextCheck=nil
        diagnostic.stringValue="上一场未能保存，请点「重试保存」。新通话单独录制。"
        updateUI()
        if incoming.session==nil {checkAgain(launch)}
    }
    func retryCallDocumentSwitch() {
        guard let launch=callLaunch,launch.saveBlocked,launch.incoming?.previousID==currentCacheID else{return}
        launch.saveBlocked=false;launch.requestedNewDocument=false
        drivePendingCall()
    }
    private func checkAgain(_ launch:CallPromptLaunch) {
        guard callLaunch===launch,!quitting else{return}
        let next=DispatchWorkItem { [weak self,weak launch] in
            guard let self,let launch else{return}
            self.startCallRecording(launch)
        }
        launch.nextCheck?.cancel();launch.nextCheck=next
        DispatchQueue.main.asyncAfter(deadline:.now()+0.05,execute:next)
    }
    private func prepareIncomingCall(_ launch:CallPromptLaunch,previousID:String) {
        guard launch.incoming==nil,canOpenCall(launch) else{return}
        let incoming=CallPromptCapture(previousID:previousID,localOnly:localOnlyMode)
        launch.incoming=incoming
        guard !incoming.localOnly else{return}
        let fixture=testingCall ? startupCredentialFixture:nil
        guard !Credential.offline || fixture != nil else{incoming.error="录音服务未准备好";return}
        incoming.credentialJob.run(timeout:Credential.promptTimeout,work:{
            if let fixture {return try fixture()}
            return try Credential.load()
        }) { [weak self,weak launch,weak incoming] result in
            guard let self,let launch,let incoming,self.callLaunch===launch,launch.incoming===incoming else{return}
            if case .success(let key)=result,let key,!key.isEmpty {incoming.key=key}
            else {incoming.error="未能连接转写服务，请打开在场查看"}
            self.drivePendingCall()
        }
    }
    private func startCallRecording(_ launch:CallPromptLaunch) {
        guard callLaunch === launch,!launch.starting,!quitting else{return}
        launch.nextCheck?.cancel();launch.nextCheck=nil
        let request=launch.request
        if let error=launch.incoming?.error {abandonCall(launch,error);return}
        if launch.incoming?.session==nil && (!mayUseCallPrompt || launch.startupExpired) {
            abandonCall(launch,"尚未收音，请在在场中重试");return
        }
        if [.connecting,.recording].contains(phase.phase) {
            abandonCall(launch,phase.phase == .recording ? "在场已在录音":"正在启动，尚未确认收音")
            return
        }
        if historyReader != nil || libraryOpenJob.waiting || pendingLibraryOpen != nil {
            returnToCurrent()
            guard historyReader==nil,!libraryOpenJob.waiting,pendingLibraryOpen==nil else{
                abandonCall(launch,"历史笔记未保存，请打开在场");return
            }
        }
        if let previous=currentCacheID,launch.incoming==nil,
           !preparingModels,!credentialReadJob.busy,!meetingDeletionBusy,!audioAssetOperationBusy,
           !qaWriteJob.waiting,pendingAppendCaptureID==nil,
           Bundle.main.object(forInfoDictionaryKey:"LocalRecordingAllowed") as? Bool==true {
            prepareIncomingCall(launch,previousID:previous)
            guard callLaunch===launch else{return}
        }
        if !launch.requestedSave,phase.phase == .paused {
            guard recordingControlInFlight==nil else{checkAgain(launch);return}
            guard canOpenCall(launch) else{return}
            launch.requestedSave=true
            launch.note("finishing")
            finishRecording()
        }
        let released=child==nil || callReleasedGeneration==workerGeneration
        if let incoming=launch.incoming,launch.worker==nil,released,
           !incoming.credentialJob.waiting,!preparingModels,!credentialReadJob.busy,
           !meetingDeletionBusy,!audioAssetOperationBusy,!qaWriteJob.waiting,phase.phase != .paused {
            guard (incoming.previousID==currentCacheID || currentCacheID==nil),localOnlyMode==incoming.localOnly,
                  pendingAppendCaptureID==nil,canOpenCall(launch) else{
                abandonCall(launch,"会议或录音设置已更改，请重新开始");return
            }
            guard incoming.localOnly || incoming.key?.isEmpty==false else{
                abandonCall(launch,incoming.error ?? "未能连接转写服务，请打开在场查看");return
            }
            let command=freshRecordingRequest(bundle:"*system*",key:incoming.key)
            startWorker(incoming.key,overrideRequest:command,incoming:incoming)
            guard callLaunch===launch else{return}
            if let error=incoming.error {abandonCall(launch,error);return}
            updateRecordingDashboard()
        }
        if launch.saveBlocked {
            if launch.incoming?.session==nil {checkAgain(launch)}
            return
        }
        let busy=newMeetingRequested || child != nil || processingAudio || preparingModels
            || cacheReadJob.waiting || cacheExportJob.waiting || qaWriteJob.waiting || resumeBusy
            || credentialReadJob.busy || meetingDeletionBusy || audioAssetOperationBusy
            || phase.phase == .stopping || phase.phase == .paused
            || (launch.incoming != nil && launch.worker==nil)
        if busy || currentCacheID != nil {
            if !busy {
                guard !launch.requestedNewDocument else {
                    if launch.incoming != nil {blockCallDocumentSwitch()}
                    else {abandonCall(launch,"上一场保存未完成，请打开在场")}
                    return
                }
                if launch.worker==nil && !canOpenCall(launch) {return}
                launch.requestedNewDocument=true
                launch.note("saving")
                guard notesController?.flushForClosing() != false else {
                    if launch.incoming != nil {blockCallDocumentSwitch()}
                    else {abandonCall(launch,"上一场笔记未保存，请打开在场")}
                    return
                }
                requestNewMeeting()
            }
            if !launch.warned,launch.incoming?.session==nil,Date().timeIntervalSince(request.requestedAt)>=1 {
                launch.warned=true;notifyCall(request,launch.worker==nil ? "正在结束上一场，尚未收音":"正在启动，尚未收音")
            }
            checkAgain(launch)
            return
        }
        if let incoming=launch.incoming {
            adoptIncomingCall(launch,incoming)
            return
        }
        guard canOpenCall(launch) else{return}
        launch.starting=true
        launch.note("starting")
        toggle()
        watchCallRecordingStart(launch)
    }

    func inspectPendingCall(_ incoming:CallPromptCapture) {
        guard let launch=callLaunch,launch.incoming===incoming,launch.worker==incoming.generation else{return}
        incoming.inspect { event in
            if event["type"] as? String=="started",event["audio_frames_received"] as? Bool==true,
               (event["capture"] as? Bool != false || (self.testingCall && event["mock"] as? Bool==true)),
               let session=event["session"] as? String,let id=event["cache_id"] as? String,
               !session.isEmpty,session != activeSession,id != incoming.previousID,UUID(uuidString:id) != nil,
               incoming.session==nil {
                incoming.session=session
                let first=MeetingAbsoluteTime(event["absolute_clock"])?.date(0) ?? Date()
                incoming.firstFrame=first
                launch.note("capturing",at:first)
                notifyCall(launch.request,"新通话已收音，上一场仍在保存",recording:true)
                updateRecordingDashboard()
            }
            if event["type"] as? String=="error" && incoming.session==nil {
                incoming.error="没有收到新通话音频，请打开在场查看"
            }
        }
        if let error=incoming.error {abandonCall(launch,error)}
    }
    func finishPendingCallExit(_ incoming:CallPromptCapture) {
        guard let launch=callLaunch,launch.incoming===incoming,incoming.exitReceived,incoming.eofReceived else{return}
        inspectPendingCall(incoming)
        if incoming.session==nil {abandonCall(launch,"新通话未能开始录音，请打开在场查看")}
        else {incoming.stopping=true;updateRecordingDashboard()}
    }
    private func adoptIncomingCall(_ launch:CallPromptLaunch,_ incoming:CallPromptCapture) {
        guard callLaunch===launch,launch.worker==incoming.generation,currentCacheID==nil,child==nil else{return}
        launch.starting=true
        launch.note("attached")
        suppressAutomaticRefinementAfterStop=false
        adoptTitleProvider(key:incoming.key);incoming.key=nil
        localOnlyMode=incoming.localOnly;sessionLocalOnly=incoming.localOnly
        confirmedScope=true;useMic=true;newRecordingPending=false
        sessionSource=sourceName;source.stringValue=sourceName+(incoming.localOnly ? " · 本地录音（不上传）":" · 实时转写")
        sourceActivity=SourceActivity();phase=UIState();phase.phase = .connecting
        child=incoming.process;workerInput=incoming.input
        workerExitReceived=incoming.exitReceived;workerEOFReceived=incoming.eofReceived
        readLock.lock()
        workerGeneration=incoming.generation;pending=incoming.transfer();drainScheduled=false
        readLock.unlock()
        buffer=Data();launch.incoming=nil
        drain()
        if incoming.skippedPreview {diagnostic.stringValue="部分实时文字未显示，录音保留在本场会议，稍后可从会议记录重开"}
        if launch.awaitingStart {watchCallRecordingStart(launch)}
        updateUI()
    }
    func cancelOrFinishPendingCall() {
        guard let launch=callLaunch,let incoming=launch.incoming else{return}
        if incoming.session==nil {abandonCall(launch,"已取消新通话录音",cancelled:true)}
        else {incoming.finish();updateRecordingDashboard()}
    }
    func closePendingCallOnQuit() {
        guard let launch=callLaunch else{return}
        launch.nextCheck?.cancel();callLaunch=nil
        guard let incoming=launch.incoming else{return}
        incoming.finish()
        guard let process=incoming.process,process.isRunning else{return}
        terminationJobsPending+=1
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {if process.isRunning {process.interrupt()}}
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            process.waitUntilExit()
            DispatchQueue.main.async { [weak self] in
                guard let self else{return}
                self.terminationJobsPending-=1;self.completeApplicationTerminationIfReady()
            }
        }
    }

    /// Called again after any asynchronous credential prompt. No delayed
    /// callback can start a new meeting on behalf of an expired click.
    func canOpenCall(_ launch:CallPromptLaunch)->Bool {
        guard callLaunch === launch,!quitting else{return false}
        guard mayUseCallPrompt,testingCall || !launch.request.revoked(in:RuntimeConfiguration.dataRoot()),
              launch.request.mayStart(at:Date(),observations:callActivity()) else{
            if launch.starting,phase.phase == .connecting,child==nil {
                phase.phase = .idle
                diagnostic.stringValue="通话已结束或请求已过期，未开始录音";updateUI()
            }
            abandonCall(launch,"通话已结束或请求已过期，未开始录音",cancelled:true)
            return false
        }
        return true
    }

    func noteCallAudio(_ event:[String:Any]) {
        guard let launch=callLaunch,launch.starting,launch.worker==workerGeneration,
              let current=activeSession,event["session"] as? String==current,
              let track=event["source_id"] as? String,let state=event["state"] as? String else{return}
        if state=="inactive" || state=="capture_unavailable" {launch.callTracks.remove(track);return}
        guard state=="receiving" else{return}
        let source=CallPromptObservation(bundleID:event["bundle_id"] as? String,executablePath:nil,input:false,output:true)
        guard CallPromptClassifier.kind(source)==launch.request.kind else{return}
        launch.callTracks.insert(track)
    }

    // Bind in the worker callback itself. A stop can arrive before the next
    // status timer fires, especially for short calls.
    func bindCallRecordingIfStarted() {
        guard let launch=callLaunch,launch.starting,launch.awaitingStart,phase.phase == .recording else{return}
        watchCallRecordingStart(launch)
    }
    private func watchCallRecordingStart(_ launch:CallPromptLaunch) {
        guard callLaunch === launch,!quitting,launch.awaitingStart else{return}
        if phase.phase == .recording,launch.worker==workerGeneration,let session=activeSession {
            launch.session=session
            let first=absoluteTime?.anchors.first.map{Date(timeIntervalSince1970:$0.unix)} ?? Date()
            let delay=launch.note("capturing",at:first)
            // Give the app tap one short interval to report its first admitted
            // buffer. This only controls the status message, never capture.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.45){[weak self] in
                guard let self,self.callLaunch===launch,self.phase.phase == .recording,
                      launch.owns(worker:self.workerGeneration,session:self.activeSession) else{return}
                let sources:String
                if self.mutedSources.contains("microphone") || self.mutedSources.contains("computer") {sources="已开录，有声轨静音"}
                else {sources=launch.callAudioReady ? "双方声轨已接入":"已开录，通话声待确认"}
                let text=delay>=2 ? sources+" · 晚约 \(Int(delay.rounded())) 秒":sources
                self.notifyCall(launch.request,text,recording:true)
            }
            return
        }
        guard phase.phase == .connecting,launch.worker==nil || launch.worker==workerGeneration else{
            abandonCall(launch,"未确认收音，请打开在场查看");return
        }
        guard !launch.startupExpired,mayUseCallPrompt else{
            abandonCall(launch,"未能及时开始，请在在场中重试");return
        }
        if !launch.warned,Date().timeIntervalSince(launch.request.requestedAt)>=1 {
            launch.warned=true;notifyCall(launch.request,"正在启动，尚未收音")
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1){[weak self] in self?.watchCallRecordingStart(launch)}
    }
}
