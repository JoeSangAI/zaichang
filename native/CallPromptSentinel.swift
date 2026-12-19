import AppKit
import CoreAudio
import Darwin

// 在场来电提示: a login item with no window and no Dock icon. It never opens an audio
// stream. CoreAudio tells it when any app starts or stops using the microphone or the
// speaker; it then reads a small process list and goes back to sleep.

final class AudioProcessWatcher {
    var onChange:()->Void={}
    private var blocks:[AudioObjectID:AudioObjectPropertyListenerBlock]=[:]
    private let queue=DispatchQueue.main
    private static func address(_ selector:AudioObjectPropertySelector)->AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    }
    // On macOS 15 the IsRunningInput/IsRunningOutput listeners stay silent; IsRunning and
    // Devices do fire. A call that rings first and opens the microphone later may change
    // neither, so the delegate also looks again every half second while a call app is
    // using audio (see CallPromptState.callAppActive).
    private static let activity=[kAudioProcessPropertyIsRunning,kAudioProcessPropertyDevices,kAudioProcessPropertyIsRunningInput,kAudioProcessPropertyIsRunningOutput]

    func start() {
        var list=Self.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),&list,queue){[weak self] _,_ in self?.refresh()}
        refresh()
    }
    private func refresh() {
        // If the list cannot be read this time, keep every listener as it is.
        guard let list=CallPromptAudio.processObjectList() else{onChange();return}
        let current=Set(list)
        // A process missing from the list has exited and CoreAudio has destroyed its
        // object with its listeners; removing them only logs "no object with given ID".
        for object in blocks.keys where !current.contains(object) {blocks[object]=nil}
        for object in current where blocks[object]==nil {
            let block:AudioObjectPropertyListenerBlock={[weak self] _,_ in self?.onChange()}
            for selector in Self.activity {var address=Self.address(selector);AudioObjectAddPropertyListenerBlock(object,&address,queue,block)}
            blocks[object]=block
        }
        onChange()
    }

}

final class PromptPanel:NSPanel {override var canBecomeKey:Bool {true}}

/// The charcoal capsule of 在场's recording bar.
final class CapsuleView:NSView {
    override init(frame:NSRect) {
        super.init(frame:frame);wantsLayer=true;layer?.masksToBounds=false
        layer?.borderWidth=MeetingVisualStyle.charcoalBorderWidth;layer?.shadowOpacity=0.16;layer?.shadowRadius=10;layer?.shadowOffset=CGSize(width:0,height:-3)
        appearance=NSAppearance(named:.darkAqua)
    }
    required init?(coder:NSCoder) {fatalError("init(coder:) has not been implemented")}
    override var wantsUpdateLayer:Bool {true}
    override func updateLayer() {
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor=MeetingVisualStyle.charcoal.cgColor;self.layer?.borderColor=MeetingVisualStyle.charcoalBorder.cgColor
            self.layer?.shadowColor=NSColor.black.cgColor
        }
    }
    override func layout() {
        super.layout();layer?.cornerRadius=bounds.height/2
        layer?.shadowPath=CGPath(roundedRect:bounds,cornerWidth:bounds.height/2,cornerHeight:bounds.height/2,transform:nil)
    }
}

/// MeetingVisualStyle's contrast checks throw this; the app defines it in CapturePrimitives.
struct Failure:Error {let code:String}

final class SentinelDelegate:NSObject,NSApplicationDelegate {
    let watcher=AudioProcessWatcher()
    var state=CallPromptState()
    var requests:[CallPromptKind:CallPromptRequest]=[:]
    var shownRequest:UUID?
    var panel:PromptPanel?
    var hideTimer:Timer?
    var recheckTimer:Timer?
    var pollTimer:Timer?
    var dataRoot:URL {
        let info=Bundle.main.infoDictionary ?? [:]
        let name=(info["DataRootName"] as? String).flatMap{!$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." ? $0:nil} ?? "ZaichangStandalone"
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent(name,isDirectory:true)
    }
    /// The login item lives at 在场.app/Contents/Library/LoginItems/在场来电提示.app.
    var mainApp:URL {Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()}

    func applicationDidFinishLaunching(_ note:Notification) {
        let center=DistributedNotificationCenter.default(),channel=Bundle.main.bundleIdentifier ?? ""
        let build=CallPromptRequest.protocolBuild(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "")
        // 在场 says its build after an update (or "off"); a login item left from another build steps aside.
        center.addObserver(forName:CallPromptRequest.versionNotification,object:nil,queue:.main){note in
            guard let value=note.object as? String,value.hasPrefix(channel+"|") else{return}
            if value != channel+"|"+build {NSApp.terminate(nil)}
        }
        center.addObserver(forName:CallPromptRequest.stateNotification,object:channel,queue:.main){[weak self] note in
            guard let self,let text=note.userInfo?["text"] as? String,
                  let raw=note.userInfo?["id"] as? String,raw==self.shownRequest?.uuidString,
                  self.state.showing==nil else{return}
            self.present(text:text,button:nil,seconds:4,live:note.userInfo?["recording"] as? Bool==true)
        }
        // Shows one card without watching anything, to check how it looks.
        if let index=CommandLine.arguments.firstIndex(of:"--preview-card"),index+1<CommandLine.arguments.count {
            let value=CommandLine.arguments[index+1]
            if value=="ended" {present(text:"通话已结束",button:("停止录音",#selector(stopRecording(_:)),.wechat),seconds:30,live:false)}
            else if value=="done" {present(text:"已开始录音",button:nil,seconds:30)}
            else if let kind=CallPromptKind(rawValue:value) {present(text:kind.connectedText,button:("开始录音",#selector(startRecording(_:)),kind),seconds:30)}
            return
        }
        watcher.onChange={[weak self] in self?.evaluate()}
        watcher.start()
    }
    func evaluate() {
        recheckTimer?.invalidate();recheckTimer=nil
        let observations=CallPromptAudio.snapshot()
        if CallPromptState.callAppActive(observations) {
            if pollTimer==nil {pollTimer=Timer.scheduledTimer(withTimeInterval:0.5,repeats:true){[weak self] _ in self?.evaluate()}}
        } else {pollTimer?.invalidate();pollTimer=nil}
        let oldRequests=state.requested
        let actions=state.step(now:Date(),observations:observations)
        for kind in oldRequests.subtracting(state.requested) {
            // The call ended before there was a microphone to stop. Invalidate
            // the click even if a previous save or OS prompt is still pending.
            if !actions.contains(.showEnded(kind)),let start=requests.removeValue(forKey:kind) {
                if shownRequest==start.id {shownRequest=nil;close(keepState:true)}
                send(start.followup(.cancel))
            }
        }
        for action in actions {
            switch action {
            case .showConnected(let kind):present(text:kind.connectedText,button:("开始录音",#selector(startRecording(_:)),kind),seconds:15)
            case .showEnded(let kind):present(text:"通话已结束",button:("停止录音",#selector(stopRecording(_:)),kind),seconds:15,live:false)
            case .hide:close()
            case .recheck(let date):
                recheckTimer=Timer.scheduledTimer(withTimeInterval:max(0.1,date.timeIntervalSinceNow+0.05),repeats:false){[weak self] _ in self?.evaluate()}
            }
        }
    }
    @objc func startRecording(_ sender:NSButton) {
        guard let kind=sender.identifier.flatMap({CallPromptKind(rawValue:$0.rawValue)}) else{return}
        guard state.showing == .connected(kind) else{return}
        let request=CallPromptRequest(action:.start,kind:kind)
        state.didRequestRecording(kind)
        requests[kind]=request;shownRequest=request.id
        present(text:"正在启动，尚未收音",button:nil,seconds:CallPromptRequest.maxAge,live:false)
        send(request)
    }
    @objc func stopRecording(_ sender:NSButton) {
        guard let kind=sender.identifier.flatMap({CallPromptKind(rawValue:$0.rawValue)}) else{return}
        guard state.showing == .ended(kind),let start=requests.removeValue(forKey:kind) else{return}
        shownRequest=nil;close()
        send(start.followup(.stop))
    }
    func send(_ request:CallPromptRequest) {
        do {try request.write(root:dataRoot)} catch {present(text:"没能通知在场，请直接打开在场",button:nil,seconds:6);return}
        // A running 在场 hears the notification; one that is not running reads the file as it starts.
        DistributedNotificationCenter.default().postNotificationName(CallPromptRequest.requestNotification,object:Bundle.main.bundleIdentifier,userInfo:nil,deliverImmediately:true)
        if request.action == .start {
            let configuration=NSWorkspace.OpenConfiguration();configuration.activates=false
            NSWorkspace.shared.openApplication(at:mainApp,configuration:configuration){[weak self] _,error in
                if error != nil {DispatchQueue.main.async{self?.present(text:"没能打开在场，请手动打开",button:nil,seconds:6)}}
            }
        }
    }
    /// The same charcoal capsule, dot and vermilion button as 在场's recording bar.
    func present(text:String,button:(String,Selector,CallPromptKind)?,seconds:TimeInterval,live:Bool=true) {
        close(keepState:true)
        let height:CGFloat=50,margin:CGFloat=14
        let title=NSTextField(labelWithString:text);title.font=MeetingVisualStyle.textFont(14,weight:.semibold);title.textColor = .white
        let subtitle=NSTextField(labelWithString:"在场");subtitle.font=MeetingVisualStyle.textFont(11);subtitle.textColor=MeetingVisualStyle.capsuleSecondary
        for field in [title,subtitle] {field.sizeToFit();field.lineBreakMode = .byTruncatingTail}
        var control:RecordingPrimaryButton?
        if let (name,action,kind)=button {
            let item=RecordingPrimaryButton(frame:.zero);item.title=name;item.target=self;item.action=action;item.keyEquivalent="\r"
            item.identifier=NSUserInterfaceItemIdentifier(kind.rawValue)
            item.font=MeetingVisualStyle.textFont(13,weight:.semibold)
            if action == #selector(startRecording(_:)) {item.image=NSImage(size:NSSize(width:18,height:18))}
            else {
                // A small square, the size of the record glyph's strokes.
                item.brandedRecordGlyph=false
                item.image=NSImage(size:NSSize(width:18,height:18),flipped:false){_ in
                    NSColor.white.setFill();NSBezierPath(roundedRect:NSRect(x:4.5,y:4.5,width:9,height:9),xRadius:2,yRadius:2).fill();return true
                }
            }
            let textWidth=(name as NSString).size(withAttributes:[.font:item.font!]).width
            item.frame.size=NSSize(width:ceil(textWidth)+18+8+28,height:34)
            control=item
        }
        let textWidth=min(220,max(title.frame.width,subtitle.frame.width))
        let width=18+6+10+textWidth+(control.map{16+$0.frame.width+8} ?? 22)
        let screen=NSScreen.main?.visibleFrame ?? NSRect(x:0,y:0,width:1440,height:900)
        // The window is larger than the capsule so its shadow is not clipped.
        let frame=NSRect(x:screen.maxX-width-12-margin,y:screen.maxY-height-8-margin,width:width+margin*2,height:height+margin*2)
        let panel=PromptPanel(contentRect:frame,styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        panel.level = .statusBar;panel.isFloatingPanel=true;panel.hidesOnDeactivate=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary];panel.backgroundColor = .clear;panel.isOpaque=false;panel.hasShadow=false
        let root=NSView(frame:NSRect(origin:.zero,size:frame.size));panel.contentView=root
        let capsule=CapsuleView(frame:NSRect(x:margin,y:margin,width:width,height:height));root.addSubview(capsule)
        let dot=NSView(frame:NSRect(x:18,y:(height-6)/2,width:6,height:6));dot.wantsLayer=true;dot.layer?.cornerRadius=3
        dot.layer?.backgroundColor=(live ? MeetingVisualStyle.capsuleLive:MeetingVisualStyle.capsuleIdleDot).cgColor;capsule.addSubview(dot)
        title.frame=NSRect(x:34,y:height/2-1,width:textWidth,height:20);subtitle.frame=NSRect(x:34,y:height/2-17,width:textWidth,height:15)
        capsule.addSubview(title);capsule.addSubview(subtitle)
        if let control {control.frame.origin=NSPoint(x:width-control.frame.width-8,y:(height-control.frame.height)/2);capsule.addSubview(control)}
        if control != nil {panel.makeKeyAndOrderFront(nil)} else {panel.orderFrontRegardless()}
        self.panel=panel
        hideTimer=Timer.scheduledTimer(withTimeInterval:seconds,repeats:false){[weak self] _ in self?.close()}
    }
    func close(keepState:Bool=false) {
        hideTimer?.invalidate();hideTimer=nil
        panel?.orderOut(nil);panel=nil
        if !keepState {state.dismissed()}
    }
}

@main
enum CallPromptSentinelMain {
    static func main() {
        let app=NSApplication.shared;let delegate=SentinelDelegate()
        app.delegate=delegate;app.setActivationPolicy(.accessory);app.run()
    }
}
