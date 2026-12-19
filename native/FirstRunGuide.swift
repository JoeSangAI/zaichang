import AppKit

/// What a new install needs, in one list. A release that adds a permission or a
/// service adds a step here; people who already finished the guide see just that step.
struct FirstRunStep {
    enum Kind:String {case transcription,recording}
    let kind:Kind
    /// True when an unfinished step is worth interrupting the launch for.
    let opensGuide:Bool
    /// System permission prompts this step prepares people for. Checked against Info.plist.
    let usageKeys:[String]
    static let all=[
        FirstRunStep(kind:.transcription,opensGuide:true,usageKeys:[]),
        FirstRunStep(kind:.recording,opensGuide:false,usageKeys:["NSMicrophoneUsageDescription","NSAudioCaptureUsageDescription"]),
    ]
}

/// Check only the account, never send meeting content. Decline redirects and avoid shared cookies/cache.
final class BailianAccountCheck:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {completionHandler(nil)}
    static func issue(_ status:Int,_ data:Data?)->String? {
        switch status {
        case 200:
            guard let data,let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],let rows=json["data"] as? [[String:Any]],rows.contains(where:{($0["id"] as? String)?.isEmpty == false}) else{return "没读到可用模型，请检查百炼权限后重试。"}
            return nil
        case 401:return "密钥无效，请重新复制百炼北京地域的密钥。"
        case 402:return "请检查百炼账户余额，充值后重试。"
        case 403:return "没有访问权限，请检查百炼北京地域的授权。"
        case 429:return "请求过多，请稍后再试。"
        default:return "暂时连不上百炼，请检查网络后重试。"
        }
    }
    static func start(_ value:String,done:@escaping (String?)->Void)->URLSessionDataTask {
        var request=URLRequest(url:URL(string:"https://\(ModelRoutes.dashScopeHost)/compatible-mode/v1/models")!)
        request.setValue("Bearer "+value,forHTTPHeaderField:"Authorization")
        let config=URLSessionConfiguration.ephemeral;config.timeoutIntervalForRequest=10;config.timeoutIntervalForResource=15
        config.urlCache=nil;config.httpCookieStorage=nil;config.urlCredentialStorage=nil
        let session=URLSession(configuration:config,delegate:BailianAccountCheck(),delegateQueue:nil)
        let task=session.dataTask(with:request) {data,response,error in
            let problem=issue(error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0,data)
            DispatchQueue.main.async {done(problem)}
        }
        task.resume();session.finishTasksAndInvalidate();return task
    }
}

enum FirstRunAssistantStatus {case checking,ready,notInstalled,needsLogin}

enum FirstRunCodexProbe {
    /// Same search path the assistant runtime starts with, so "connected" here means it will start.
    static func status(searchPaths:[String]=RuntimeConfiguration.toolSearchPaths,timeout:TimeInterval=8)->FirstRunAssistantStatus {
        guard let codex=searchPaths.map({$0+"/codex"}).first(where:{FileManager.default.isExecutableFile(atPath:$0)}) else{return .notInstalled}
        let child=Process();child.executableURL=URL(fileURLWithPath:codex);child.arguments=["login","status"]
        child.standardInput=FileHandle.nullDevice;child.standardOutput=FileHandle.nullDevice;child.standardError=FileHandle.nullDevice
        var environment=ProcessInfo.processInfo.environment
        environment.removeValue(forKey:"MEMORY_ENGINE_TOKEN")
        environment.removeValue(forKey:"MEMORY_ENGINE_TOKEN_FILE")
        environment["PATH"]=(searchPaths+[environment["PATH"] ?? ""]).joined(separator:":");child.environment=environment
        let finished=DispatchSemaphore(value:0);child.terminationHandler={_ in finished.signal()}
        do {try child.run()} catch {return .notInstalled}
        // A slow answer is not evidence of a missing login; the assistant panel reports the real state.
        guard finished.wait(timeout:.now()+timeout) == .success else {child.terminate();return .checking}
        return child.terminationStatus == 0 ? .ready:.needsLogin
    }
}

/// One card, one decision: a transcription key, or recording only for now. The assistant's Codex is optional
/// and lives in Settings; system permissions are asked by macOS the first time a recording starts.
final class FirstRunGuide:NSObject {
    static let keyURL=URL(string:"https://bailian.console.aliyun.com/?tab=model#/api-key")!
    private var checking:URLSessionDataTask?;private var requestID=UUID()
    private weak var owner:Delegate?
    private let seenFile:URL,meetings:URL
    private(set) var skipped=Set<FirstRunStep.Kind>()
    let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:480,height:260),styleMask:[.titled],backing:.buffered,defer:false)
    private let sampleTabs=NSSegmentedControl(labels:["会议原文","看决定","谁来做？"],trackingMode:.selectOne,target:nil,action:nil)
    private let sampleText=NSTextField(wrappingLabelWithString:"")
    private var sampleViews=[NSView](),accountViews=[NSView]()
    private var sampleButton:NSButton!
    private let heading=NSTextField(labelWithString:"开始用在场")
    fileprivate var showingExample:Bool {!sampleTabs.isHidden && keyField.isHidden}
    private var accountError=false
    private let keyField=NSSecureTextField(),keyMessage=NSTextField(labelWithString:"")
    init(owner:Delegate,dataRoot:URL=RuntimeConfiguration.dataRoot(),meetings:URL?=nil) {
        self.owner=owner;seenFile=dataRoot.appendingPathComponent("first-run.json")
        self.meetings=meetings ?? dataRoot.appendingPathComponent("SessionCache")
        super.init();build()
    }
    var seen:Set<String> {
        get {
            guard let data=try? Data(contentsOf:seenFile),let value=try? JSONSerialization.jsonObject(with:data) as? [String:Any] else{return []}
            return Set(value["seen"] as? [String] ?? [])
        }
        set {
            try? FileManager.default.createDirectory(at:seenFile.deletingLastPathComponent(),withIntermediateDirectories:true)
            if let data=try? JSONSerialization.data(withJSONObject:["schema":1,"seen":newValue.sorted()],options:[.sortedKeys]) {try? data.write(to:seenFile,options:.atomic)}
        }
    }
    private var hasRecorded:Bool {!((try? FileManager.default.contentsOfDirectory(atPath:meetings.path)) ?? []).filter{!$0.hasPrefix(".")}.isEmpty}
    func isDone(_ kind:FirstRunStep.Kind)->Bool {
        switch kind {
        case .transcription:return owner?.stored ?? false
        case .recording:return hasRecorded
        }
    }
    var activeStep:FirstRunStep.Kind? {
        FirstRunStep.all.first{$0.opensGuide && !isDone($0.kind) && !skipped.contains($0.kind)}?.kind
    }
    /// Launch path: stay quiet unless a step this person has not seen actually needs them.
    func presentIfNeeded(completion:(()->Void)?=nil) {
        guard let owner else{completion?();return}
        var seen=self.seen
        for step in FirstRunStep.all where isDone(step.kind) {seen.insert(step.kind.rawValue)}
        self.seen=seen
        let needed=FirstRunStep.all.filter{$0.opensGuide && !seen.contains($0.kind.rawValue) && !isDone($0.kind)}
        // Someone who has already started a meeting is not interrupted.
        if !needed.isEmpty,owner.window.attachedSheet==nil,owner.phase.phase == .idle,owner.currentCacheID==nil || owner.mock {present(example:true)}
        completion?()
    }
    func present(example:Bool=false) {
        guard let owner,owner.window.attachedSheet==nil else{return}
        skipped=[];accountError=false;showSample(example);keyMessage.stringValue="";keyMessage.isHidden=true;owner.window.beginSheet(panel);panel.makeFirstResponder(example ? sampleTabs as NSView : keyField as NSView)
    }
    private static let transcriptionNote="在阿里云百炼选择北京地域，创建密钥并粘贴到下方。验证只查询模型列表。开启转写后，音频将发送到百炼，按你的账号计费。"
    private static let samplePages=[
        "00:12　小林：周五就开放报名吗？教室还没定。\n00:18　小夏：先不公开。周四中午前我确认场地。\n00:24　小林：好，等你确认，我再发报名链接。",
        "决定　场地确认前，暂不开放报名。\n\n周五只是提议，不是已定日期。点「会议原文」核对 00:12 和 00:18 的发言。",
        "小夏　周四中午前确认场地。　原文 00:18\n小林　场地确认后再发报名链接。　原文 00:24\n\n小林没有承诺具体发布时间。"
    ]
    @objc private func changeSample() {
        guard Self.samplePages.indices.contains(sampleTabs.selectedSegment) else{return}
        sampleText.stringValue=Self.samplePages[sampleTabs.selectedSegment];fit()
    }
    fileprivate func showSample(_ visible:Bool) {
        guard checking==nil else{return}
        for view in accountViews {view.isHidden=visible}
        keyMessage.isHidden=visible || !accountError
        for view in sampleViews {view.isHidden = !visible}
        sampleButton.isHidden=visible
        heading.stringValue=visible ? "先看一场示例会议":"连接百炼，开启转写"
        sampleTabs.selectedSegment=0;changeSample()
        if panel.isVisible {panel.makeFirstResponder(visible ? sampleTabs as NSView : keyField as NSView)}
    }
    fileprivate func selectExample(_ index:Int)->String {
        sampleTabs.selectedSegment=index;changeSample();return sampleText.stringValue
    }
    private func build() {
        panel.isReleasedWhenClosed=false;panel.backgroundColor=MeetingVisualStyle.surface
        let title=heading;title.font=MeetingVisualStyle.titleFont(22);title.textColor=MeetingVisualStyle.ink
        let intro=wrapping(Self.transcriptionNote,size:13,color:MeetingVisualStyle.muted)
        keyField.placeholderString="粘贴百炼 API 密钥";keyField.font = .systemFont(ofSize:13);keyField.bezelStyle = .roundedBezel;keyField.target=self;keyField.action=#selector(start)
        keyField.translatesAutoresizingMaskIntoConstraints=false;keyField.widthAnchor.constraint(equalToConstant:424).isActive=true
        keyMessage.font = .systemFont(ofSize:12);keyMessage.textColor=MeetingVisualStyle.accentText;keyMessage.isHidden=true
        let permissions=wrapping(detail(.recording),size:12,color:MeetingVisualStyle.muted)
        let create=SpeakerPillButton(title:"去百炼创建密钥 ↗",primary:false,small:true) {NSWorkspace.shared.open(Self.keyURL)}
        let later=SpeakerPillButton(title:"先只录音",primary:false) {[weak self] in self?.skip(.transcription)}
        let begin=SpeakerPillButton(title:"验证并保存",primary:true) {[weak self] in self?.start()}
        let footer=NSStackView(views:[create,NSView(),later,begin]);footer.orientation = .horizontal;footer.spacing=8;footer.alignment = .centerY
        sampleButton=SpeakerPillButton(title:"看示例",primary:false,small:true) {[weak self] in self?.showSample(true)}
        let header=NSStackView(views:[title,NSView(),sampleButton]);header.orientation = .horizontal;header.widthAnchor.constraint(equalToConstant:424).isActive=true
        let caption=wrapping("工作坊报名  ·  以下为预写示例，不录音、不调用模型。",size:12,color:MeetingVisualStyle.muted)
        sampleTabs.target=self;sampleTabs.action=#selector(changeSample);sampleTabs.selectedSegment=0
        sampleText.font = .systemFont(ofSize:14);sampleText.textColor=MeetingVisualStyle.ink;sampleText.preferredMaxLayoutWidth=424;sampleText.widthAnchor.constraint(equalToConstant:424).isActive=true
        let use=SpeakerPillButton(title:"开启转写…",primary:true) {[weak self] in self?.showSample(false)}
        let local=SpeakerPillButton(title:"先只录音",primary:false) {[weak self] in self?.skip(.transcription)}
        let choices=NSStackView(views:[NSView(),local,use]);choices.orientation = .horizontal;choices.spacing=8;choices.widthAnchor.constraint(equalToConstant:424).isActive=true
        let choiceNote=wrapping("只录音无需账号，文件保存在本机。转写和纪要使用你的百炼账号，按用量计费。选择后不会自动开录。",size:12,color:MeetingVisualStyle.muted)
        sampleText.heightAnchor.constraint(greaterThanOrEqualToConstant:82).isActive=true
        sampleViews=[caption,sampleTabs,sampleText,choiceNote,choices];accountViews=[intro,keyField,permissions,footer]
        for view in sampleViews {view.isHidden=true}
        let page=NSStackView(views:[header,intro,keyField,keyMessage,permissions,footer]+sampleViews);page.orientation = .vertical;page.alignment = .leading;page.spacing=12
        page.setCustomSpacing(18,after:intro);page.setCustomSpacing(20,after:permissions)
        page.translatesAutoresizingMaskIntoConstraints=false
        let content=panel.contentView!;content.addSubview(page)
        NSLayoutConstraint.activate([page.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:28),page.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-28),
                                     page.topAnchor.constraint(equalTo:content.topAnchor,constant:26),page.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-22),
                                     content.widthAnchor.constraint(equalToConstant:480),footer.widthAnchor.constraint(equalTo:page.widthAnchor)])
        fit()
    }

    private func fit() {
        panel.contentView?.layoutSubtreeIfNeeded()
        if let size=panel.contentView?.fittingSize,size.height>0 {panel.setContentSize(NSSize(width:480,height:size.height))}
    }
    private func wrapping(_ text:String,size:CGFloat,color:NSColor)->NSTextField {
        let field=NSTextField(wrappingLabelWithString:text);field.font = .systemFont(ofSize:size);field.textColor=color;field.isSelectable=false
        field.preferredMaxLayoutWidth=424;field.translatesAutoresizingMaskIntoConstraints=false;field.widthAnchor.constraint(equalToConstant:424).isActive=true
        return field
    }
    func detail(_ kind:FirstRunStep.Kind)->String {
        switch kind {
        case .transcription:return isDone(kind) ? "密钥已保存在这台 Mac。":Self.transcriptionNote
        case .recording:return "第一次录音时，macOS 可能会询问麦克风和电脑声音权限。请允许你要录制的声音来源。"
        }
    }

    @objc func start() {
        guard sampleTabs.isHidden else{return}
        if keyField.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,isDone(.transcription) {complete();return}
        guard let owner,checking==nil else{return}
        let value=CredentialInput(raw:keyField.stringValue)
        if let issue=value.issue {message(issue);return}
        if owner.mock {finishKey(value.normalized,nil);return}
        guard !owner.offlineQA,!Credential.offline,owner.authorized else{message("当前版本不能联网验证密钥。");return}
        keyField.isEnabled=false;sampleButton.isEnabled=false;message("正在核对百炼账号…")
        let id=UUID();requestID=id
        checking=BailianAccountCheck.start(value.normalized) {[weak self] issue in
            guard let self,self.checking != nil,self.panel.sheetParent != nil,self.requestID==id else{return}
            self.finishKey(value.normalized,issue)
        }
    }
    private func message(_ text:String) {accountError=true;keyMessage.stringValue=text;keyMessage.isHidden=false;fit()}
    private func finishKey(_ value:String,_ issue:String?) {
        checking=nil;keyField.isEnabled=true;sampleButton.isEnabled=true
        guard let owner else{return}
        if let problem=issue ?? owner.storeBailianKey(value) {message(problem);panel.makeFirstResponder(keyField);return}
        keyField.stringValue="";complete()
        if !owner.mock {owner.showTransientFeedback("百炼账号已验证，密钥已保存")}
    }
    func fillKeyForChecks(_ value:String) {keyField.stringValue=value}
    /// "先只录音" makes recording-only the start choice, so the record button works without a key.
    func skip(_ kind:FirstRunStep.Kind) {
        if kind == .transcription {owner?.selectRecordingModeFromChip(1)}
        skipped.insert(kind);if activeStep==nil {complete()}
    }
    func complete() {
        requestID=UUID();checking?.cancel();checking=nil;keyField.isEnabled=true;sampleButton.isEnabled=true;keyField.stringValue=""
        var seen=self.seen;seen.formUnion(FirstRunStep.all.map{$0.kind.rawValue});self.seen=seen
        owner?.window.endSheet(panel);panel.orderOut(nil)
    }
}

extension Delegate {
    /// Saves the transcription key; returns what to show when it could not be saved.
    func storeBailianKey(_ raw:String)->String? {
        let value=CredentialInput(raw:raw)
        if let issue=value.issue {return issue}
        do {
            if mock {try vault.save(value.normalized)} else {guard authorized else{return "没能保存密钥，请重试。"};try Credential.save(value.normalized)}
            clearMissingCredentialHint();return nil
        } catch {return stored ? "没能更换密钥，原密钥仍可用。请重试。":"没能保存密钥，请重试。"}
    }
    func clearMissingCredentialHint() {
        if diagnostic.stringValue=="去设置里填写百炼密钥" {diagnostic.stringValue="密钥已保存";if currentCacheID==nil {empty?.stringValue="开始后，会议文字会出现在这里"}}
    }
    /// Codex is optional: with it the assistant can look things up, use tools and listen; without it, it still answers.
    @objc func showCodexConnection() {
        guard !mock,!offlineQA,!Credential.offline,let button=settingsCodexButton,button.isEnabled else{return}
        button.isEnabled=false
        DispatchQueue.global(qos:.userInitiated).async {
            let status=FirstRunCodexProbe.status()
            DispatchQueue.main.async {[weak self] in
                button.isEnabled=true
                guard let self,self.sheet.isVisible,self.sheet.attachedSheet==nil else{return}
                if status == .ready || status == .checking {self.refreshCodexRow();return}
                let alert=NSAlert(),missing=status == .notInstalled
                alert.messageText=missing ? "安装 ChatGPT 桌面版（可选）":"用 ChatGPT 登录 Codex"
                alert.informativeText=missing ? "下载并打开 Mac 版 ChatGPT，登录后回到设置检测。只用百炼也可以提问。":"将在浏览器中登录。连接后，助理可以通过本机 Codex 查资料、使用工具和旁听。"
                alert.addButton(withTitle:missing ? "去官网下载":"打开登录页");alert.addButton(withTitle:"取消")
                alert.beginSheetModal(for:self.sheet) {response in
                    guard response == .alertFirstButtonReturn else{return}
                    if missing {NSWorkspace.shared.open(URL(string:"https://openai.com/chatgpt/desktop/")!);return}
                    self.beginCodexLogin()
                }
            }
        }
    }
    private func beginCodexLogin() {
        let paths=RuntimeConfiguration.toolSearchPaths
        guard codexLogin==nil,let path=paths.map({$0+"/codex"}).first(where:{FileManager.default.isExecutableFile(atPath:$0)}) else{refreshCodexRow();return}
        let child=Process();child.executableURL=URL(fileURLWithPath:path);child.arguments=["login"]
        child.standardInput=FileHandle.nullDevice;child.standardOutput=FileHandle.nullDevice;child.standardError=FileHandle.nullDevice
        var env=ProcessInfo.processInfo.environment;env["PATH"]=paths.joined(separator:":");env.removeValue(forKey:"MEMORY_ENGINE_TOKEN");env.removeValue(forKey:"MEMORY_ENGINE_TOKEN_FILE");child.environment=env
        child.terminationHandler={ [weak self] process in DispatchQueue.main.async {
            guard let self,self.codexLogin===process else{return}
            self.codexLogin=nil;self.settingsCodexButton?.isEnabled=true
            if process.terminationStatus==0 {self.refreshCodexRow()} else {self.settingsCodexState?.stringValue="登录未完成，请重试。"}
        }}
        do {try child.run();codexLogin=child;settingsCodexButton?.isEnabled=false;settingsCodexState?.stringValue="请在浏览器确认登录…"} catch {settingsCodexState?.stringValue="无法打开登录，请检查 ChatGPT 安装。";return}
        DispatchQueue.main.asyncAfter(deadline:.now()+180) {[weak self,weak child] in
            if let child,self?.codexLogin===child,child.isRunning {child.terminate()}
        }
    }
    @objc func checkForUpdatesFromSettings() {
        dismissSettings();AppUpdater.shared.showOrCheck()
    }
    @objc func showFirstRunGuide() {
        guard !recordingBusy else{return}
        let guide=firstRunGuide ?? FirstRunGuide(owner:self);firstRunGuide=guide;guide.present()
    }
    func presentFirstRunGuideIfNeeded() {
        guard !mock,!offlineQA,!Credential.offline else{return}
        let guide=FirstRunGuide(owner:self);firstRunGuide=guide;guide.presentIfNeeded()
    }
}

@MainActor func firstRunGuideChecks(directory:URL) throws -> [String] {
    guard Credential.offline,directory.path.contains("/.runtime/") else{throw Failure(code:"first_run_scope")}
    var checks:[String]=[]
    func check(_ value:Bool,_ name:String)throws {guard value else{throw Failure(code:"first_run_"+name)};checks.append(name)}
    let fm=FileManager.default,root=directory.appendingPathComponent("first-run-\(UUID().uuidString)")
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    defer {try? fm.removeItem(at:root)}

    // A release that adds a system permission cannot ship until the guide prepares people for it.
    let covered=Set(FirstRunStep.all.flatMap(\.usageKeys))
    let requested=Set((Bundle.main.infoDictionary ?? [:]).keys.filter{$0.hasSuffix("UsageDescription")})
    for code in [0,301,400,401,402,403,429,500] {try check(BailianAccountCheck.issue(code,nil) != nil,"reject_http_\(code)")}
    try check(BailianAccountCheck.issue(200,Data("<html>".utf8)) != nil,"reject_captive_page")
    try check(BailianAccountCheck.issue(200,Data(#"{"data":[]}"#.utf8)) != nil,"reject_empty_list")
    try check(BailianAccountCheck.issue(200,Data(#"{"data":[{"id":"qwen-flash"}]}"#.utf8)) == nil,"accept_model_list")
    try check(requested.isSubset(of:covered),"guide_covers_every_system_permission_\(requested.subtracting(covered).sorted())")
    try check(RuntimeConfiguration.toolSearchPaths.contains(NSHomeDirectory()+"/.local/bin"),"assistant_search_path_includes_user_install")

    // The probe runs a real executable and reads only its exit status.
    func fakeCodex(_ script:String?)throws->[String] {
        let bin=root.appendingPathComponent(UUID().uuidString);try fm.createDirectory(at:bin,withIntermediateDirectories:true)
        if let script {
            let file=bin.appendingPathComponent("codex");try ("#!/bin/sh\n"+script+"\n").write(to:file,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:file.path)
        }
        return [bin.path]
    }
    try check(FirstRunCodexProbe.status(searchPaths:try fakeCodex(nil)) == .notInstalled,"probe_finds_missing_codex")
    try check(FirstRunCodexProbe.status(searchPaths:try fakeCodex("exit 0")) == .ready,"probe_accepts_login")
    try check(FirstRunCodexProbe.status(searchPaths:try fakeCodex("exit 1")) == .needsLogin,"probe_reports_missing_login")
    try check(FirstRunCodexProbe.status(searchPaths:try fakeCodex("sleep 5"),timeout:0.2) == .checking,"probe_timeout_is_not_success")

    let owner=Delegate();owner.previewRenderOnly=true;owner.recoveryRootOverride=root.appendingPathComponent("SessionCache")
    owner.applicationDidFinishLaunching(Notification(name:NSApplication.didFinishLaunchingNotification))
    defer {owner.window.orderOut(nil)}
    func snapshot(_ guide:FirstRunGuide,_ name:String)throws {
        let target=guide.panel.contentView!;target.layoutSubtreeIfNeeded()
        let bitmap=target.bitmapImageRepForCachingDisplay(in:target.bounds)!
        target.effectiveAppearance.performAsCurrentDrawingAppearance{target.cacheDisplay(in:target.bounds,to:bitmap)}
        if let context=NSGraphicsContext(bitmapImageRep:bitmap) {
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
            target.effectiveAppearance.performAsCurrentDrawingAppearance {MeetingVisualStyle.surface.setFill();NSRect(origin:.zero,size:bitmap.size).fill(using:.destinationOver)}
            NSGraphicsContext.restoreGraphicsState()
        }
        try bitmap.representation(using:.png,properties:[:])!.write(to:directory.appendingPathComponent(name+".png"))
    }
    func guide(_ name:String)->FirstRunGuide {
        let data=root.appendingPathComponent(name)
        return FirstRunGuide(owner:owner,dataRoot:data,meetings:data.appendingPathComponent("SessionCache"))
    }
    try fm.createDirectory(at:directory,withIntermediateDirectories:true)

    // A key already saved: never interrupt, and remember that silently.
    owner.vault.bytes=Data("fake_key".utf8)
    let quiet=guide("quiet");quiet.presentIfNeeded()
    try check(owner.window.attachedSheet==nil && quiet.seen==["transcription"],"configured_install_sees_no_guide")

    // A new install starts with a local example. Credentials come later.
    owner.vault.bytes=nil
    let new=guide("new");new.presentIfNeeded()
    try check(owner.window.attachedSheet===new.panel && new.activeStep == .transcription,"new_install_offers_optional_transcription")
    try check(new.panel.frame.height>150 && new.panel.frame.height<420,"guide_is_one_small_card_\(new.panel.frame.height)")
    try check(new.showingExample,"starts_with_example_not_a_credential")
    try snapshot(new,"first-run-0-start")
    try check(new.selectExample(0).contains("00:12") && new.selectExample(1).contains("暂不开放") && new.selectExample(2).contains("周四中午"),"sample_views")
    try snapshot(new,"first-run-2-demo")
    new.start();try check(owner.vault.bytes==nil && !new.seen.contains("transcription") && owner.window.attachedSheet===new.panel,"demo_does_not_save_or_finish_setup")
    new.showSample(false)
    try check(!new.showingExample,"setup_after_example")
    try snapshot(new,"first-run-1-key")
    new.fillKeyForChecks("  ");new.start()
    try check(owner.vault.bytes==nil && owner.window.attachedSheet===new.panel,"blank_key_is_refused")
    new.fillKeyForChecks("fake_guide_key");new.start()
    try check(owner.vault.load()=="fake_guide_key" && owner.window.attachedSheet==nil,"saved_key_closes_the_card")
    try check(Set(FirstRunStep.all.map{$0.kind.rawValue}).isSubset(of:new.seen),"finishing_marks_every_step_seen")

    // Recording only for now: the card closes, and the next launch doesn't ask again.
    owner.vault.bytes=nil
    let later=guide("later");later.presentIfNeeded();later.skip(.transcription)
    try check(owner.window.attachedSheet==nil,"record_only_closes_the_card")
    let again=guide("later");again.presentIfNeeded()
    try check(owner.window.attachedSheet==nil,"skipped_key_does_not_nag")

    // Having recorded answers the recording step; it never opens the guide alone.
    owner.vault.bytes=Data("fake_key".utf8)
    let recorded=root.appendingPathComponent("recorded");try fm.createDirectory(at:recorded.appendingPathComponent("SessionCache/meeting"),withIntermediateDirectories:true)
    let done=FirstRunGuide(owner:owner,dataRoot:recorded,meetings:recorded.appendingPathComponent("SessionCache"));done.presentIfNeeded()
    try check(owner.window.attachedSheet==nil && done.isDone(.recording),"existing_meetings_count_as_recorded")
    owner.vault.bytes=nil
    return checks
}
