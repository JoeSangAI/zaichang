import AppKit
import AVFoundation

let speakerLinkPrefix="speaker\u{1F}"

// One transient editor reuses the document's naming and durable learning owner.
// Opening, searching, dismissing and model updates never confirm an identity.
final class SpeakerConfirmationController:NSObject,NSTextFieldDelegate,NSPopoverDelegate,AVAudioPlayerDelegate {
    weak var owner:Delegate?
    let popover=NSPopover()
    let field=NSTextField(string:"")
    let status=NSTextField(wrappingLabelWithString:"")
    let confirm=NSButton(title:"确认",target:nil,action:nil)
    let candidates=NSStackView()
    // Whether naming one line also teaches the voice. The standing choice lives in 声音记忆.
    var learnsVoice=false
    private var service:SharedPersonIdentityService?
    private var searchWork:DispatchWorkItem?
    private var selectedPerson:SharedPersonReference?
    private var segmentIDs:[String]=[]
    private var groupIDs:[String]=[]
    private var session=""
    private var draftKey=""
    private var committed=false
    private var cancelDraft=false
    // Typed text with no input method still composing: the only text worth keeping as a draft.
    private var settledText:String?
    private var candidateValues:[SharedPersonCandidate]=[]
    private var readingPosition:Delegate.TranscriptReadingPosition?
    private var readingRevision=0
    private var documentGeneration=0
    private var openedSelection=NSRange(location:0,length:0)
    private var openedNames:[String:String]=[:]
    private var openedCache:String?
    private var quickCandidate:VoiceprintRecommendation?
    private var quickKey:SessionSpeakerKey?
    // The same guess while the box is narrowed to one line.
    private var setAside:VoiceprintRecommendation?
    private var quickSaveInFlight=false
    // Set when the editor opened from a speaker's name: the name covers that
    // whole person, past and future turns, rather than one sentence.
    private var speakerKey:SessionSpeakerKey?
    // What was clicked. A live turn can start with someone else's or nobody's
    // words, so the turn's first part says nothing about this person.
    private var openedSegment=""
    private var invitation:VoiceprintRecommendation?
    // Opened from a line in the transcript rather than from the avatar row.
    private var fromLine=false
    // The voice behind the line, kept while the box is narrowed to the line.
    private var wholeKey:SessionSpeakerKey?
    private let scopeSwitch=NSSegmentedControl()
    private let people=NSStackView()
    private let asks=NSTextField(labelWithString:"听起来是这个人，对吗？")
    private var meetingNames:[String]=[]
    // What the field held before anyone typed.
    private var openedText=""
    private var voiceSpellings:[(spelling:String,name:String)]=[]
    private var openedViewportY:CGFloat=0
    private let listen=NSButton(title:"",target:nil,action:nil)
    private let previewJob=CacheReadJob()
    // The line the box quotes is the line it plays.
    private var previewID=""
    private var previewPlayer:AVAudioPlayer?
    private var previewRevision=0
    init(owner:Delegate) {self.owner=owner;super.init()}
    // The guess is being replaced by something the user typed.
    private var quickEditing:Bool {quickCandidate.map{$0.name != field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)} ?? false}
    func present(segment:String,anchor:NSView?=nil,showPopover:Bool=true,wholeSpeaker:Bool=false,fromLine:Bool=false) {
        guard let owner,let item=owner.namingItem(segment),let current=owner.activeSession else{return}
        self.fromLine=fromLine && wholeSpeaker
        session=current;openedCache=owner.currentCacheID;openedSegment=segment
        // A draft belongs to the voice: its longest line, which the avatar opens with, keeps changing.
        draftKey=current+"|"+(wholeSpeaker && !fromLine ? owner.naming.key(segment:segment).map{[$0.source,$0.epoch,$0.identity].joined(separator:"|")} ?? segment:segment)
        readingPosition=owner.captureTranscriptReadingPosition()
        readingRevision=owner.transcriptReadingRestoreRevision;documentGeneration=owner.meetingDocumentGeneration;openedSelection=owner.output.selectedRange();openedViewportY=owner.scroll?.contentView.bounds.origin.y ?? 0
        let turn=owner.readingTurns().first{$0.id==segment || $0.parts.contains{$0.0==segment}}
        segmentIDs=turn?.parts.map(\.0) ?? [segment]
        if segmentIDs.isEmpty {segmentIDs=[segment]}
        for id in segmentIDs {if let item=owner.namingItem(id) {owner.naming.register(segment:id,item:item)}}
        if let key=owner.naming.key(segment:segment) {
            groupIDs=owner.naming.segmentIDs(for:key).filter{owner.namingItem($0) != nil}
        }
        for id in Set(segmentIDs+groupIDs) {if owner.namingItem(id) != nil {openedNames[id]=owner.naming.name(segment:id) ?? ""}}
        if let key=owner.naming.key(segment:segment),let candidate=owner.voiceprintRecommendation(for:key) {
            quickCandidate=candidate;quickKey=key
        }
        selectedPerson=owner.naming.personReference(segment:segment)
        if !wholeSpeaker || fromLine,let key=owner.naming.key(segment:segment),
           segmentIDs.allSatisfy({owner.naming.displayName(segment:$0)==nil}),
           let question=owner.invitationQuestion(key,segments:segmentIDs) {
            invitation=question
            let supported=Set(question.support.map(\.id))
            segmentIDs=segmentIDs.filter{supported.contains($0)}
        }
        let guess=quickCandidate?.name ?? invitation?.name ?? owner.naming.displayName(segment:segment)?.editableValue ?? ""
        field.stringValue=owner.confirmationDrafts[draftKey] ?? guess;openedText=guess
        if field.stringValue != selectedPerson?.name {selectedPerson=nil}
        // Lines already given to someone else keep their names when the voice is named.
        if wholeSpeaker,quickCandidate==nil,invitation==nil,!groupIDs.isEmpty {speakerKey=owner.naming.key(segment:segment)}
        // One box for every way in: hear the line, say who it is. The field starts
        // with the best guess or the current name. Enter, 确认 or a name below saves.
        let root=MeetingDocumentView();root.translatesAutoresizingMaskIntoConstraints=false
        asks.font = .systemFont(ofSize:12);asks.textColor=MeetingVisualStyle.muted
        field.delegate=self;field.setAccessibilityLabel("发言人姓名")
        // An NSTextField made with init(string:) also sends its action when editing
        // ends, so merely clicking elsewhere saved whatever was in the box, half-typed
        // pinyin included, over the name already there.
        field.target=nil;field.action=nil;field.cell?.sendsActionOnEndEditing=false
        field.translatesAutoresizingMaskIntoConstraints=false
        confirm.target=self;confirm.action=#selector(commit);confirm.bezelStyle = .rounded;confirm.setContentCompressionResistancePriority(.required,for:.horizontal)
        field.setContentHuggingPriority(.defaultLow,for:.horizontal)
        let entry=NSStackView(views:[field,confirm]);entry.spacing=8;entry.widthAnchor.constraint(equalToConstant:292).isActive=true
        candidates.orientation = .vertical;candidates.alignment = .leading;candidates.spacing=4;candidates.isHidden=true
        people.orientation = .horizontal;people.spacing=6;people.widthAnchor.constraint(lessThanOrEqualToConstant:292).isActive=true
        status.font = .systemFont(ofSize:12);status.textColor = .secondaryLabelColor;status.isHidden=true
        status.translatesAutoresizingMaskIntoConstraints=false;status.widthAnchor.constraint(equalToConstant:292).isActive=true
        learnsVoice=VoiceprintLearningPolicy().isEnabled && segmentIDs.allSatisfy { id in
            guard let item=owner.namingItem(id) else{return false}
            let speaker=item["speaker"] as? [String:Any] ?? [:]
            return speaker["basis"] as? String != "multiple" && speaker["reason"] as? String != "overlap"
        }
        limitHistoryLearning()
        // The line: the one clicked, the one the guess rests on, or this voice's longest.
        func longest(_ ids:[String])->String? {
            ids.compactMap{id in owner.namingItem(id).map{(id,$0)}}.filter{$0.1["final"] as? Bool==true}
                .max{let a=($0.1["end"] as? Double ?? 0)-($0.1["start"] as? Double ?? 0),b=($1.1["end"] as? Double ?? 0)-($1.1["start"] as? Double ?? 0);return a<b}?.0
        }
        let aboutLine=self.fromLine || (speakerKey==nil && quickCandidate==nil)
        previewID=(aboutLine ? longest(segmentIDs):quickCandidate?.support.first{owner.namingItem($0.id) != nil}?.id ?? longest(groupIDs)) ?? segment
        let spoken=(aboutLine ? turn?.parts.compactMap{$0.1["text"] as? String}.joined():owner.namingItem(previewID)?["text"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        listen.target=self;listen.action=#selector(listenQuickVoice);listen.isBordered=false;listen.imageScaling = .scaleProportionallyUpOrDown
        listen.contentTintColor=MeetingVisualStyle.ink;listen.setAccessibilityLabel("试听这一句");showListening(false)
        listen.translatesAutoresizingMaskIntoConstraints=false;listen.widthAnchor.constraint(equalToConstant:28).isActive=true;listen.heightAnchor.constraint(equalToConstant:28).isActive=true
        let heard=NSStackView(views:[listen]);heard.spacing=8;heard.alignment = .centerY
        if !spoken.isEmpty {
            let line=NSTextField(wrappingLabelWithString:"“"+spoken+"”");line.font = .systemFont(ofSize:13);line.textColor=MeetingVisualStyle.ink;line.maximumNumberOfLines=3;line.lineBreakMode = .byWordWrapping;line.cell?.truncatesLastVisibleLine=true
            line.preferredMaxLayoutWidth=232
            let block=NSView();block.wantsLayer=true;block.layer?.cornerRadius=10;block.layer?.backgroundColor=MeetingVisualStyle.quietFill.cgColor
            block.translatesAutoresizingMaskIntoConstraints=false;line.translatesAutoresizingMaskIntoConstraints=false;block.addSubview(line)
            NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo:block.leadingAnchor,constant:12),line.trailingAnchor.constraint(equalTo:block.trailingAnchor,constant:-12),
                                         line.topAnchor.constraint(equalTo:block.topAnchor,constant:8),line.bottomAnchor.constraint(equalTo:block.bottomAnchor,constant:-8),block.widthAnchor.constraint(equalToConstant:256)])
            heard.addArrangedSubview(block)
        }
        var counts:[String:Int]=[:]
        for reading in owner.readingTurns() {if let name=reading.parts.first.flatMap({owner.naming.name(segment:$0.0)}) {counts[name,default:0]+=1}}
        let own=(speakerKey ?? quickKey).flatMap{owner.naming.displayName(speaker:$0)?.value}
        meetingNames=counts.filter{$0.key != own}.sorted{$0.value != $1.value ? $0.value>$1.value:$0.key<$1.key}.map(\.key)
        // From a line in the transcript the box can be about that line alone. A
        // person already named here keeps their name unless "本场全部" is chosen,
        // because the voice model sometimes puts a second person into a named voice.
        scopeSwitch.isHidden=true
        if self.fromLine,let key=speakerKey ?? quickKey {
            let turns=owner.readingTurns().filter{turn in turn.parts.contains{owner.naming.key(segment:$0.0)==key}}.count
            scopeSwitch.segmentCount=2;scopeSwitch.setLabel("只改这一段",forSegment:0);scopeSwitch.setLabel("本场全部 \(turns) 轮",forSegment:1)
            scopeSwitch.trackingMode = .selectOne;scopeSwitch.controlSize = .small;scopeSwitch.target=self;scopeSwitch.action=#selector(scopeChanged)
            scopeSwitch.setAccessibilityLabel("修改范围");scopeSwitch.isHidden=false
            wholeKey=key
            if owner.naming.name(speaker:key) != nil {setAside=quickCandidate;quickCandidate=nil;speakerKey=nil}
            scopeSwitch.selectedSegment=speakerKey==nil && quickCandidate==nil ? 0:1
        }
        applyScope()
        let fields:[NSView]=[heard,asks,entry,people,candidates,scopeSwitch,status]
        let column=NSStackView(views:fields);column.orientation = .vertical;column.alignment = .leading;column.spacing=12;column.translatesAutoresizingMaskIntoConstraints=false
        root.addSubview(column)
        NSLayoutConstraint.activate([column.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:16),column.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-16),column.topAnchor.constraint(equalTo:root.topAnchor,constant:16),column.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-16)])
        let vc=NSViewController();vc.view=root;popover.contentViewController=vc;popover.behavior = .transient;popover.delegate=self
        root.layoutSubtreeIfNeeded();popover.contentSize=NSSize(width:324,height:root.fittingSize.height)
        if showPopover && !owner.documentIsPreview {
            if let anchor {show(from:anchor,anchor.bounds)}
            else if let range=owner.incrementalTranscript.range(forTurn:segment) ?? owner.incrementalTranscript.range(forPart:segment) {
                let rect=owner.output.firstRect(forCharacterRange:NSRange(location:range.location,length:1),actualRange:nil)
                let local=owner.output.convert(owner.window.convertFromScreen(rect),from:nil)
                show(from:owner.output,local)
            }
            popover.contentViewController?.view.window?.makeFirstResponder(field)
            service=SharedPersonIdentityService(root:owner.root);search();listenQuickVoice()
        }
        refreshValidity()
        owner.voiceprintManagementOwner.voiceprintService?.profiles { [weak self] archive,_ in
            self?.voiceSpellings=(archive?.knownPeople ?? []).flatMap{person in ([person.name]+person.aliases).map{($0,person.name)}};self?.refreshPeople()
        }
        _ = item
    }
    // A popover closes as soon as the view it hangs on is removed or hidden. The
    // avatar row is rebuilt every few seconds while people talk, which closed
    // this box mid-word. The window itself outlives both the row and the text.
    func show(from view:NSView,_ rect:NSRect) {
        guard let host=view.window?.contentView else{return}
        let visible=view.convert(rect,to:host).intersection(host.bounds)
        // A line scrolled out of sight still gets its box, in the middle of the window.
        let place=visible.isNull ? NSRect(x:host.bounds.midX,y:host.bounds.midY,width:1,height:1):visible
        popover.show(relativeTo:place,of:host,preferredEdge:host.isFlipped ? .maxY:.minY)
    }
    // One row of names. Before anyone types: the people of this meeting. While
    // typing: whoever matches, here or in the voice library under any spelling, so
    // an old name reaches that person instead of quietly starting a second one.
    private var hasTyped:Bool {let text=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines);return !text.isEmpty && text != openedText}
    private func refreshPeople() {
        let text=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines),query=text.lowercased(),typed=hasTyped
        let offered=typed ? meetingNames.filter{$0.lowercased().contains(query)}+voiceSpellings.filter{$0.spelling.lowercased().contains(query)}.map(\.name):meetingNames
        var names:[String]=[]
        for name in offered where name != text && !names.contains(name) && !candidateValues.contains(where:{$0.reference.name==name}) {names.append(name)}
        for view in people.arrangedSubviews {people.removeArrangedSubview(view);view.removeFromSuperview()}
        func chip(_ title:String,_ action:Selector,_ label:String) {
            let button=NSButton(title:title,target:self,action:action);button.bezelStyle = .rounded;button.controlSize = .small;button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow,for:.horizontal);button.setAccessibilityLabel(label);people.addArrangedSubview(button)
        }
        if quickCandidate != nil,!typed {chip("不是",#selector(rejectQuickVoice),"不是这个人")}
        for name in names.prefix(typed ? 3:4) {chip(name,#selector(pickName(_:)),"这是"+name)}
        people.isHidden=people.arrangedSubviews.isEmpty
        resizePopover()
    }
    // A picked name replaces whatever an input method is still composing; left in
    // place, that pinyin made the click do nothing.
    private func pick(_ name:String) {field.abortEditing();field.stringValue=name;settledText=name}
    @objc private func pickName(_ sender:NSButton) {pick(sender.title);selectedPerson=nil;refreshValidity();commit()}
    // A known other spelling becomes the library's name for that person. Not when
    // the typed name is somebody's own name, nor when several people share it, nor
    // when the library's name is what is being corrected: that would undo the edit.
    private func libraryName(for typed:String)->String {
        let same=voiceSpellings.filter{$0.spelling.lowercased()==typed.lowercased()}
        if same.contains(where:{$0.name==typed}) {return typed}
        let names=Set(same.map(\.name))
        guard names.count==1,let name=names.first else{return typed}
        let current=(speakerKey ?? quickKey).flatMap{owner?.naming.displayName(speaker:$0)?.value} ?? owner?.naming.displayName(segment:openedSegment)?.value
        return name==current ? typed:name
    }
    func libraryNameForChecks(_ typed:String,spellings:[(spelling:String,name:String)])->String {voiceSpellings=spellings;return libraryName(for:typed)}
    func onlyThisForChecks() {narrowToThisTurn()}
    var lineScopeForChecks:Int {scopeSwitch.selectedSegment}
    func wholeForChecks()->Bool {guard wholeKey != nil else{return false};scopeSwitch.selectedSegment=1;scopeChanged();return speakerKey != nil || quickCandidate != nil}
    var offeredForChecks:[String] {people.arrangedSubviews.compactMap{($0 as? NSButton)?.title}}
    func startTurnWithForChecks(_ id:String) {segmentIDs.insert(id,at:0)}
    private func narrowToThisTurn() {
        if wholeKey==nil {wholeKey=speakerKey ?? quickKey}
        scopeSwitch.selectedSegment=0;scopeChanged()
    }
    @objc private func scopeChanged() {
        if scopeSwitch.selectedSegment==1 {
            if let guess=setAside {quickCandidate=guess;setAside=nil} else if quickCandidate==nil {speakerKey=wholeKey}
        } else {
            if let guess=quickCandidate {setAside=guess;quickCandidate=nil}
            speakerKey=nil
        }
        applyScope()
        popover.contentViewController?.view.window?.makeFirstResponder(field)
    }
    // A line keeps an empty field (who said it?); the whole voice starts from its name.
    private func applyScope() {
        guard let owner else{return}
        asks.isHidden=quickCandidate==nil
        let whole=speakerKey != nil || quickCandidate != nil
        field.placeholderString=whole ? "这是谁？":"这段是谁说的？"
        if let key=wholeKey ?? speakerKey,let start=(quickCandidate ?? setAside)?.name ?? owner.naming.displayName(speaker:key)?.value {
            if whole {if field.stringValue.isEmpty {field.stringValue=start};openedText=start}
            else {if field.stringValue==start {field.stringValue=""};openedText=""}
        }
        refreshValidity();refreshPeople()
    }
    private func historySelectionEligible(_ ids:[String])->Bool {
        guard let owner else{return false}
        let items=ids.compactMap{owner.namingItem($0)}
        return items.count==ids.count && historicalVoiceClearSelection(items,session:session)
    }
    private func limitHistoryLearning() {
        guard let owner,owner.isHistoryReader else{return}
        if owner.voiceprintManagementOwner.recordingBusy || !historySelectionEligible(segmentIDs) {learnsVoice=false}
    }
    func controlTextDidChange(_ obj:Notification) {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {settledText=field.stringValue}
        selectedPerson=nil;refreshValidity();search();refreshPeople()}
    func control(_ control:NSControl,textView:NSTextView,doCommandBy commandSelector:Selector)->Bool {
        if commandSelector==#selector(NSResponder.insertNewline(_:)) {if textView.hasMarkedText(){return false};commit();return true}
        if commandSelector==#selector(NSResponder.cancelOperation(_:)) {cancelDraft=true;popover.close();return true}
        return false
    }
    private func refreshValidity() {
        let value=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        confirm.isEnabled = !value.isEmpty && value.count<=80 && !value.unicodeScalars.contains{CharacterSet.controlCharacters.contains($0)}
    }
    private func showQuickStatus(_ message:String) {
        status.stringValue=message;status.isHidden=message.isEmpty
        resizePopover()
    }
    private func resizePopover() {
        guard let view=popover.contentViewController?.view else{return}
        view.layoutSubtreeIfNeeded();popover.contentSize=NSSize(width:324,height:view.fittingSize.height)
    }
    private var previewContext:Bool {currentQuickContext}
    private var currentQuickContext:Bool {
        guard let owner else{return false}
        if let workspace=owner.workspaceOwner,workspace.displayedDocument !== owner {return false}
        return owner.activeSession==session && owner.currentCacheID==openedCache && owner.meetingDocumentGeneration==documentGeneration && !(owner.workspaceOwner ?? owner).meetingDeletionBusy
    }
    var pendingQuickName:String? {quickSaveInFlight && currentQuickContext ? quickCandidate?.name:nil}
    var speakerSaveInFlight:Bool {quickSaveInFlight && currentQuickContext}
    @objc func rejectQuickVoice() {
        guard currentQuickContext,let owner,let key=quickKey,let candidate=quickCandidate else{return}
        // More speech keeps changing the evidence; the answer is about the person.
        guard owner.voiceprintRecommendation(for:key)?.personID==candidate.personID else{showQuickStatus("候选已变化，请重新打开。");return}
        let previous=owner.naming
        guard owner.naming.dismissAutoName(key) else{return}
        let revision=owner.naming.correctionRevision
        quickSaveInFlight=true;confirm.isEnabled=false;stopQuickPreview();owner.refreshQuickVoiceCandidate()
        owner.persistSessionNames { [weak self,weak owner] result in
            guard let self,let owner else{return};self.quickSaveInFlight=false
            guard self.currentQuickContext else{return}
            switch result {
            case .success:
                owner.voiceprintCandidates.removeValue(forKey:key);owner.voiceprintManagementOwner.voiceprintService?.dismiss(key)
                // "不是" answers half the question; the box stays open for the other half.
                self.quickCandidate=nil;self.setAside=nil;self.quickKey=nil;self.speakerKey=key;self.field.stringValue="";self.openedText=""
                self.applyScope();self.popover.contentViewController?.view.window?.makeFirstResponder(self.field)
                owner.showTransientFeedback("已移除候选")
            case .failure:
                if owner.naming.correctionRevision==revision {owner.naming=previous}
                self.refreshValidity();self.showQuickStatus("未保存，请重试。")
            }
            owner.markAllTranscriptParentsDirty();owner.refreshOpenSpeakerReview();owner.reloadLibraryAfterVoiceprintNameWrite()
        }
    }
    private func stopQuickPreview() {
        previewRevision &+= 1;previewJob.cancel();previewPlayer?.stop();previewPlayer=nil;showListening(false)
        listen.isEnabled = owner?.voiceprintManagementOwner.audioPreviewBlocked != true
    }
    private func showListening(_ playing:Bool) {
        listen.image=NSImage(systemSymbolName:playing ? "stop.circle.fill":"play.circle.fill",accessibilityDescription:playing ? "停止":"试听")
        let blocked=owner?.voiceprintManagementOwner.audioPreviewBlocked==true
        listen.isEnabled = !blocked;listen.toolTip=blocked ? "录音时试听会被麦克风录进去；暂停后可以听":playing ? "停止":"试听"
    }
    func stopPreviewForCapture() {stopQuickPreview()}
    func cancelQuickInteraction() {stopQuickPreview();if quickCandidate != nil,!(quickEditing && currentQuickContext) {popover.close()}}
    @objc private func listenQuickVoice() {
        if previewPlayer != nil || previewJob.waiting {stopQuickPreview();return}
        guard previewContext,let owner,!owner.voiceprintManagementOwner.audioPreviewBlocked,let cache=openedCache,
              var item=owner.namingItem(previewID),let start=item["start"] as? Double,let end=item["end"] as? Double else{return}
        item["end"]=min(end,start+6)
        let root=owner.recoveryBase(),savedSession=session,revision=previewRevision
        listen.isEnabled=false
        previewJob.run(work:{try SpeakerAudioPreview.read(root:root,cacheID:cache,session:savedSession,items:[item])}) { [weak self] result in
            guard let self,self.previewContext,self.popover.isShown,self.previewRevision==revision,self.owner?.voiceprintManagementOwner.audioPreviewBlocked != true else{return}
            do {
                let clip=try result.get(),player=try AVAudioPlayer(data:SpeakerAudioPreview.listeningData(clip.wav));player.delegate=self
                guard player.prepareToPlay(),player.play() else{throw Failure(code:"quick_voice_play_failed")}
                self.previewPlayer=player;self.showListening(true)
            }catch{self.stopQuickPreview();self.showQuickStatus("原音暂时无法试听。")}
        }
    }
    func audioPlayerDidFinishPlaying(_ player:AVAudioPlayer,successfully flag:Bool) {stopQuickPreview()}
    func audioPlayerDecodeErrorDidOccur(_ player:AVAudioPlayer,error:Error?) {stopQuickPreview();showQuickStatus("试听未完成。")}
    private func search() {
        searchWork?.cancel();service?.cancel()
        let query=field.stringValue
        guard hasTyped else {showCandidates([]);return}
        let work=DispatchWorkItem { [weak self] in self?.service?.search(query:query) { [weak self] result in
            guard let self,self.field.stringValue==query,!self.committed else{return}
            self.showCandidates(Array(((try? result.get()) ?? []).prefix(3)))
        }}
        searchWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+0.2,execute:work)
    }
    func showCandidates(_ values:[SharedPersonCandidate]) {
        candidateValues=values
        for view in candidates.arrangedSubviews {candidates.removeArrangedSubview(view);view.removeFromSuperview()}
        for (index,value) in values.enumerated() {
            let detail=value.organization.isEmpty ? value.role:value.organization
            let button=NSButton(title:value.reference.name+(detail.isEmpty ? "":" · "+String(detail.prefix(24))),target:self,action:#selector(choose))
            button.tag=index;button.bezelStyle = .rounded;button.controlSize = .regular
            button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            button.widthAnchor.constraint(lessThanOrEqualToConstant:292).isActive=true
            button.toolTip=button.title
            button.setAccessibilityLabel("选择已有人员："+button.title)
            candidates.addArrangedSubview(button)
        }
        candidates.isHidden=values.isEmpty;refreshPeople()
    }
    @objc private func choose(_ sender:NSButton) {
        guard candidateValues.indices.contains(sender.tag) else{return}
        let value=candidateValues[sender.tag];selectedPerson=value.reference;pick(value.reference.name)
        refreshValidity();commit()
    }
    func setMemoryStatus(_ message:String) {if committed {status.stringValue=message}}
    @objc func commit() {
        guard let owner,confirm.isEnabled,owner.activeSession==session,owner.currentCacheID==openedCache,owner.meetingDocumentGeneration==documentGeneration else{return}
        guard quickCandidate==nil || currentQuickContext else{return}
        if let editor=field.currentEditor() as? NSTextView,editor.hasMarkedText(){showQuickStatus("还在输入拼音，选好字再确认。");return}
        if let q=invitation,q.name==field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines) {
            guard let key=owner.naming.key(segment:openedSegment),
                  let current=owner.invitationQuestion(key,segments:segmentIDs),
                  current.personID==q.personID,current.name==q.name,current.invitationID==q.invitationID,
                  Set(segmentIDs).isSubset(of:Set(current.support.map(\.id))) else{showQuickStatus("候选已变化，请重新打开。");return}
        }
        let ids=quickCandidate != nil ? groupIDs:segmentIDs,voice=speakerKey ?? (quickCandidate != nil ? quickKey:nil)
        // A name the user is typing does not depend on the suggestion it replaces.
        if let candidate=quickCandidate,let key=quickKey,!quickEditing {
            // A live speaker adds evidence all the time; the question is still about this person.
            guard let current=owner.voiceprintRecommendation(for:key),current.personID==candidate.personID,current.name==candidate.name,!ids.isEmpty else{showQuickStatus("候选已变化，请重新打开。");confirm.isEnabled=false;return}
            quickCandidate=current
        }
        if let key=voice {
            // Naming a person does not depend on the words of any turn, and a live
            // speaker's own newest turn would otherwise block every save.
            guard owner.naming.key(segment:openedSegment)==owner.naming.canonical(key) else{showQuickStatus("这段内容已更新，请重新打开确认。");confirm.isEnabled=false;return}
        } else {
            // The same holds for a line: live text is polished for a while after it is
            // spoken. Only a line that is gone, or was renamed meanwhile, has to be asked again.
            guard ids.allSatisfy({id in (owner.naming.name(segment:id) ?? "")==openedNames[id] && owner.namingItem(id) != nil}) else{showQuickStatus("这段内容已更新，请重新打开确认。");confirm.isEnabled=false;return}
        }
        limitHistoryLearning()
        let typed=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        let name=libraryName(for:typed)
        let previous=owner.naming
        // How 在场 wrote this name before the owner picked an ontology person; sent back once saved.
        let heard=(speakerKey.flatMap{owner.naming.displayName(speaker:$0)?.value} ?? owner.naming.displayName(segment:openedSegment)?.editableValue ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        let person=selectedPerson.flatMap{$0.name==name && misrecognitionWorthReporting(heard:heard,person:$0) ? $0:nil}
        let confirmationsBefore=owner.naming.voiceConfirmations.count
        let continuousLearningEnabled=VoiceprintLearningPolicy().isEnabled
        if let key=voice {
            guard owner.confirmVoice(key,name:name) != nil else{showQuickStatus("姓名未保存，请重试。");return}
        }else {guard owner.naming.nameLines(ids,name:name,person:selectedPerson,learn:continuousLearningEnabled && learnsVoice) else{return}}
        let revision=owner.naming.correctionRevision
        let operation=owner.naming.voiceConfirmations.count>confirmationsBefore ? owner.naming.voiceConfirmations.last!.id:UUID().uuidString
        let savedSession=session,savedDraftKey=draftKey,savedCache=owner.currentCacheID,savedGeneration=owner.meetingDocumentGeneration
        let turnCount=speakerKey.map{key in owner.readingTurns().filter{turn in turn.parts.contains{owner.naming.key(segment:$0.0)==key}}.count} ?? 0
        quickSaveInFlight=quickCandidate != nil || speakerKey != nil;confirm.isEnabled=false;field.isEnabled=false;showQuickStatus("正在保存…");stopQuickPreview();owner.refreshQuickVoiceCandidate()
        owner.persistSessionNames { [weak self,weak owner] result in
            self?.quickSaveInFlight=false
            guard let owner,owner.activeSession==savedSession,owner.currentCacheID==savedCache,owner.meetingDocumentGeneration==savedGeneration else{return}
            switch result {
            case .success:
                self?.committed=true;owner.confirmationDrafts.removeValue(forKey:savedDraftKey)
                if let key=voice {owner.voiceprintCandidates.removeValue(forKey:key)}
                if self?.quickCandidate != nil,let cache=savedCache,owner.naming.correctionRevision==revision {owner.quickVoiceUndoScope=(savedSession,cache,savedGeneration,revision)}
                let confirmation=self?.speakerKey != nil ? "已改为「"+name+"」：本场 \(turnCount) 轮，后面的发言也会用这个名字":self?.fromLine==true ? "这段已改为「"+name+"」，其他发言不变":self?.quickCandidate==nil ? "姓名已保存":name+" · 已确认"
                self?.popover.close();owner.showTransientFeedback(confirmation,nameUndo:true);owner.refreshOpenSpeakerReview();owner.reloadLibraryAfterVoiceprintNameWrite()
                if let person {SharedPersonIdentityService(root:owner.root).reportMisrecognition(person:person,heard:heard,session:savedSession,operation:operation)}
            case .failure:
                if owner.naming.correctionRevision==revision {owner.naming=previous;owner.markAllTranscriptParentsDirty()}
                self?.field.isEnabled=true;self?.refreshValidity();self?.showQuickStatus("姓名未保存，请重试。");owner.refreshOpenSpeakerReview()
                owner.showTransientFeedback("姓名未保存，请点姓名重试")
            }
        }
        owner.markAllTranscriptParentsDirty()
    }
    func popoverDidClose(_ notification:Notification) {
        stopQuickPreview()
        searchWork?.cancel();service?.cancel()
        guard let owner else{return}
        if cancelDraft {owner.confirmationDrafts.removeValue(forKey:draftKey)}
        else if !committed,let settledText {owner.confirmationDrafts[draftKey]=settledText}
        // A dismissal must not override navigation made while the editor was open.
        // Transcript rendering already preserves its own live anchor; its changed
        // revision also makes the old popover anchor obsolete.
        if let position=readingPosition,owner.activeSession==session,
           owner.meetingDocumentGeneration==documentGeneration,
           owner.transcriptReadingRestoreRevision==readingRevision,
           owner.output.selectedRange()==openedSelection {
            owner.restoreTranscriptReadingPosition(position)
        } else if readingPosition?.nearBottom==true,owner.activeSession==session,owner.meetingDocumentGeneration==documentGeneration,
                  abs((owner.scroll?.contentView.bounds.origin.y ?? 0)-openedViewportY)<2 {
            // The transcript stood still under the editor and live text arrived
            // meanwhile (each render moves the revision); go back to following it.
            owner.goLatest()
        }
    }
}

// Only a real spelling the person does not already carry: not empty, not a "发言人 N" label, not the name itself.
// Aliases and known misrecognitions live in the ontology; the connector checks those before queuing.
func misrecognitionWorthReporting(heard:String,person:SharedPersonReference)->Bool {
    let folded={(value:String)->String in value.precomposedStringWithCompatibilityMapping.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()}
    let value=folded(heard)
    return !value.isEmpty && heard.count<=64 && value != folded(person.name) &&
        value.range(of:"^(发言人|说话人|speaker)\\s*[0-9]*$",options:.regularExpression) == nil
}

extension Delegate {
    // The existing name undo stack remains the authority. This receipt only
    // makes the lightweight confirmation's visible undo wait for its save.
    func undoQuickVoiceConfirmationIfAvailable()->Bool {
        if quickVoiceUndoPending {return true}
        guard let scope=quickVoiceUndoScope else{return false}
        guard activeSession==scope.session,currentCacheID==scope.cache,meetingDocumentGeneration==scope.generation,naming.correctionRevision==scope.revision else{quickVoiceUndoScope=nil;return false}
        let previous=naming
        guard naming.undo() != nil else{quickVoiceUndoScope=nil;return false}
        let revision=naming.correctionRevision
        quickVoiceUndoScope=nil;quickVoiceUndoPending=true;cancelPendingVoiceprintMemory()
        persistSessionNames { [weak self] result in
            guard let self else{return};self.quickVoiceUndoPending=false
            guard self.activeSession==scope.session,self.currentCacheID==scope.cache,self.meetingDocumentGeneration==scope.generation else{return}
            switch result {
            case .success:self.showTransientFeedback("已撤销姓名确认")
            case .failure:
                if self.naming.correctionRevision==revision {self.naming=previous;self.quickVoiceUndoScope=scope}
                self.showTransientFeedback("撤销未保存，请重试",nameUndo:true)
            }
            self.markAllTranscriptParentsDirty();self.refreshOpenSpeakerReview();self.reloadLibraryAfterVoiceprintNameWrite()
        }
        markAllTranscriptParentsDirty();return true
    }
    func quickVoiceChoice()->(SessionSpeakerKey,VoiceprintRecommendation)? {
        guard let session=activeSession else{return nil}
        for key in naming.choices(session:session) {
            if let candidate=voiceprintRecommendation(for:key),candidate.recognizedSupport==nil,naming.displayName(speaker:key)?.origin != .voiceprint,!naming.values.contains(where:{naming.key(segment:$0.key)==key && $0.value != candidate.name}) {return (key,candidate)}
        }
        return nil
    }
    func refreshQuickVoiceCandidate() {
        guard let button=voiceCandidateButton else{return}
        if let name=confirmationController?.pendingQuickName {button.title=name+"？";button.isHidden=false;button.isEnabled=false;return}
        button.isEnabled=true
        guard let (_,candidate)=quickVoiceChoice() else{button.isHidden=true;return}
        button.title=candidate.name+"？";button.toolTip="确认或更正这组发言的姓名";button.setAccessibilityLabel("确认声音候选："+candidate.name);button.isHidden=false
    }
    @objc func showQuickVoiceConfirmation() {
        guard !(workspaceOwner ?? self).meetingDeletionBusy,let (key,candidate)=quickVoiceChoice(),
              let id=candidate.support.first(where:{namingItem($0.id) != nil})?.id ?? naming.segmentIDs(for:key).first,
              let anchor=voiceCandidateButton else{return}
        confirmationController?.popover.close()
        let controller=SpeakerConfirmationController(owner:self);confirmationController=controller;controller.present(segment:id,anchor:anchor)
    }
    func showSpeakerConfirmation(_ segment:String,wholeSpeaker:Bool=false,anchor:NSView?=nil,fromLine:Bool=false) {
        guard !(workspaceOwner ?? self).meetingDeletionBusy else{return}
        confirmationController?.popover.close()
        let controller=SpeakerConfirmationController(owner:self);confirmationController=controller;controller.present(segment:segment,anchor:anchor,wholeSpeaker:wholeSpeaker,fromLine:fromLine)
    }
}
