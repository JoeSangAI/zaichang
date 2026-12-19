import AppKit

// The acoustic projection belongs to a recording even after its window has
// moved on. Only new work leaves a receipt; never sweep old audio for names.
struct SavedVoiceTicket:Codable,Equatable {
    static let file="saved-voice-progress.json"
    let schema:Int
    let cacheID:String
    let session:String
    let fingerprint:String
    var state:String
    static func read(_ folder:URL)throws->Self? {
        let url=folder.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath:url.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath:url.path)) != nil else{return nil}
        let ticket=try JSONDecoder().decode(Self.self,from:SavedVoiceRecognition.read(url,limit:2048))
        guard ticket.schema==1,ticket.cacheID==folder.lastPathComponent,UUID(uuidString:ticket.cacheID) != nil,
              !ticket.session.isEmpty,ticket.session.utf8.count<=256,ticket.fingerprint.count==64,
              ["pending","matched","unmatched","failed"].contains(ticket.state) else{throw Failure(code:"saved_voice_ticket_invalid")}
        return ticket
    }
    static func write(_ data:Data,to url:URL)throws {
        guard url.standardizedFileURL==url.resolvingSymlinksInPath().standardizedFileURL,
              (try? FileManager.default.destinationOfSymbolicLink(atPath:url.path))==nil else{throw Failure(code:"saved_voice_path_invalid")}
        try data.write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    static func record(_ folder:URL,session:String)throws->Self? {
        let projection=try SavedVoiceRecognition.read(folder.appendingPathComponent(SpeakerRefinementArtifact.filename),limit:SpeakerRefinementArtifact.maximumBytes)
        guard UUID(uuidString:folder.lastPathComponent) != nil,!session.isEmpty,session.utf8.count<=256,
              let json=try JSONSerialization.jsonObject(with:projection) as? [String:Any],
              json["session"] as? String==session,json["cache_id"] as? String==folder.lastPathComponent else{throw Failure(code:"saved_voice_scope_invalid")}
        let ticket=Self(schema:1,cacheID:folder.lastPathComponent,session:session,fingerprint:historicalVoiceHash(projection),state:"pending")
        if let old=try read(folder) {
            guard old.session==session else{throw Failure(code:"saved_voice_scope_invalid")}
            if old.fingerprint==ticket.fingerprint {return old.state=="pending" ? old:nil}
        }
        try write(JSONEncoder().encode(ticket),to:folder.appendingPathComponent(file))
        return ticket
    }
    func settle(_ folder:URL,_ outcome:String)throws {
        guard state=="pending",["matched","unmatched","failed"].contains(outcome),try Self.read(folder)==self else{return}
        var done=self;done.state=outcome
        try Self.write(JSONEncoder().encode(done),to:folder.appendingPathComponent(Self.file))
    }
}

// Detached matching never opens a window, authorizes cloud work, or trains
// a voice. Merge only missing automatic fields. Retain all manual, future
// and unrelated fields including undo and enrollment confirmations.
struct SavedVoiceSnapshot {
    let folder:URL
    let original:Data?
    let request:SavedVoiceRecognitionRequest
    let names:SessionNames
    let manual:[SessionSpeakerKey:String]

    static func readNames(_ folder:URL)throws->Data? {
        let file=folder.appendingPathComponent("session-names.json")
        if !FileManager.default.fileExists(atPath:file.path),(try? FileManager.default.destinationOfSymbolicLink(atPath:file.path))==nil {return nil}
        return try SavedVoiceRecognition.read(file,limit:4*1024*1024)
    }
    static func prepare(folder:URL,session:String,domain:String)throws->Self? {
        guard UUID(uuidString:folder.lastPathComponent) != nil,
              folder.standardizedFileURL==folder.resolvingSymlinksInPath().standardizedFileURL,
              let metadata=try JSONSerialization.jsonObject(with:SavedVoiceRecognition.read(folder.appendingPathComponent("meeting.json"),limit:1024*1024)) as? [String:Any],
              metadata["session"] as? String==session,(metadata["cache_id"] as? String ?? folder.lastPathComponent)==folder.lastPathComponent,
              metadata["capture_mode"] as? String != "local_only" || metadata["upload_authorized"] as? Bool==true else{throw Failure(code:"saved_voice_scope_invalid")}
        let meeting=CachedMeeting(id:folder.lastPathComponent,directory:folder,date:Date(),writtenBytes:0,pendingBytes:0,occupiedBytes:0,tracks:try meetingAudioTracks(in:folder),audioCleaned:false,warning:false,retiredBytes:0)
        let events=try meeting.events()
        var names=SessionNames()
        for event in events {
            guard let parent=event["segment_id"] as? String else{continue}
            names.register(segment:parent,item:event)
            for run in TranscriptTimeline.speakerRuns(event) {
                names.register(segment:TranscriptTimeline.runID(parent:parent,run:run),item:run)
            }
        }
        let original=try readNames(folder)
        if let original {try names.restore(original,session:session,events:events,directory:folder)}
        let keys=names.savedVoiceKeys(session:session)
        guard keys.contains(where:{!names.autoNameIsSuppressed($0) && names.name(speaker:$0)==nil && names.autoName(for:$0)==nil}) else{return nil}
        var manual:[SessionSpeakerKey:String]=[:]
        for key in keys {manual[key]=names.name(speaker:key)}
        let request=SavedVoiceRecognitionRequest(folder:folder.path,session:session,inputKind:domain,keys:keys,sampleLimit:24)
        _=try SavedVoiceRecognition.folder(request)
        return Self(folder:folder,original:original,request:request,names:names,manual:manual)
    }
    func merged(result:SavedVoiceRecognitionResult,archive:VoiceprintArchive)throws->Data? {
        guard result.inputKind==archive.inputKind,result.session==request.session else{throw Failure(code:"saved_voice_scope_invalid")}
        var matcher=VoiceprintMatcher(archive:archive)
        matcher.reset(session:result.session);matcher.importSavedEvidence(result.evidence)
        let found=VoiceprintRecommendationService.matches(matcher,keys:Set(result.evidence.map(\.key)),manualNames:manual,shown:names.shownAutoNames(session:result.session))
        var next=names;next.validateVoiceprintArchive(archive)
        var additions:[String:[SessionAutoName]]=[:]
        for key in request.keys {
            guard let value=found.values[key],!found.conflicts.contains(key),next.name(speaker:key)==nil,!next.autoNameIsSuppressed(key),
                  next.autoName(for:key)==nil,next.voiceSuggestion(for:key)==nil || value.groupConsistent,
                  next.reconcileAutoVoiceprint(key:key,candidate:value) else{continue}
            if let name=next.autoName(for:key) {additions["autoNames",default:[]].append(name)}
            else if let part=next.voiceSuggestion(for:key) {additions["voiceSuggestions",default:[]].append(part)}
        }
        guard !additions.isEmpty else{return nil}
        let base=try original ?? names.snapshot(session:request.session)
        guard var obj=try JSONSerialization.jsonObject(with:base) as? [String:Any],obj["session"] as? String==request.session else{throw Failure(code:"saved_voice_names_changed")}
        // Rows still on file for these voices no longer load (their lines were
        // regrouped) or are the partial form of the same name; the new row replaces them.
        let replaced=Set(additions.values.joined().map(\.key))
        for field in ["autoNames","voiceSuggestions"] {
            var current=try (obj[field] as? [[String:Any]] ?? []).filter{!replaced.contains(try JSONDecoder().decode(SessionAutoName.self,from:JSONSerialization.data(withJSONObject:$0)).key)}
            for row in additions[field] ?? [] {
                if let item=try JSONSerialization.jsonObject(with:JSONEncoder().encode(row)) as? [String:Any] {current.append(item)}
            }
            if !current.isEmpty || obj[field] != nil {obj[field]=current}
        }
        let updated=try JSONSerialization.data(withJSONObject:obj,options:.sortedKeys)
        guard updated.count<=4*1024*1024 else{throw Failure(code:"saved_voice_names_too_large")}
        return updated
    }
}

extension SessionNames {
    func savedVoiceKeys(session:String)->[SessionSpeakerKey] {
        Array(choices(session:session).filter{name(speaker:$0) != nil || !autoNameIsSuppressed($0)}.sorted{
            [$0.source,$0.epoch,$0.identity].joined() < [$1.source,$1.epoch,$1.identity].joined()
        }.prefix(32))
    }
}

// Mutated only on the main queue. A cancelled pass stays owed. A failed
// pass needs a fresh projection or an explicit open, not a polling loop.
final class DeferredVoiceWork {
    let job=SpeakerRefinementJob(timeout:120)
    var pending:[String:SavedVoiceTicket]=[:]
    var attempted:[String:String]=[:]
    var running:SavedVoiceTicket?
    var scanning=false
    var contextRefreshIDs=Set<String>()
    var retriedRevision:[String:String]=[:]
    func enqueue(_ ticket:SavedVoiceTicket) {
        guard ticket.state=="pending",attempted[ticket.cacheID] != ticket.fingerprint else{return}
        if running?.cacheID==ticket.cacheID,running != ticket {cancel()}
        pending[ticket.cacheID]=ticket
    }
    func retryChangedRevision(_ id:String)->Bool {
        guard let ticket=pending[id],retriedRevision[id] != ticket.fingerprint else{return false}
        retriedRevision[id]=ticket.fingerprint;return true
    }
    func cancel() {
        if running != nil {job.cancel();running=nil}
    }
    func finish(_ ticket:SavedVoiceTicket) {
        guard pending[ticket.cacheID]==ticket else{return}
        pending.removeValue(forKey:ticket.cacheID)
        attempted[ticket.cacheID]=ticket.fingerprint
        if running==ticket {running=nil}
    }
}

extension Delegate {
    func restoreDeferredVoice(_ items:[CachedMeeting]) {
        let work=deferredVoice
        guard !isHistoryReader,!work.scanning,!quitting,!previewRenderOnly,
              !Credential.offline || savedVoiceRecognitionExecutorOverride != nil else{return}
        work.scanning=true
        let candidates=items.filter{!$0.audioCleaned && $0.transcriptionComplete}
        cacheWriteQueue.async { [weak self] in
            let tickets=candidates.compactMap{try? SavedVoiceTicket.read($0.directory)}.filter{$0.state=="pending"}
            DispatchQueue.main.async { [weak self] in
                guard let self else{return}
                work.scanning=false
                for ticket in tickets where work.pending[ticket.cacheID]==nil {work.enqueue(ticket)}
                self.drainDeferredVoice()
            }
        }
    }
    func settleVisibleVoice(_ id:String,session:String,hash:String?,outcome:String) {
        let owner=voiceprintManagementOwner,work=owner.deferredVoice
        guard let ticket=work.pending[id],ticket.session==session,ticket.fingerprint==hash else{return}
        work.finish(ticket)
        let folder=recoveryBase().appendingPathComponent(id)
        cacheWriteQueue.async {try? ticket.settle(folder,outcome)}
    }
    func drainDeferredVoice() {
        let work=deferredVoice
        guard !isHistoryReader,!previewRenderOnly,!savedVoiceRecognitionBlocksHistory,
              !processingAudio,!meetingDeletionBusy,!libraryOpenJob.busy,pendingLibraryOpen==nil,
              !newMeetingRequested,callLaunch?.incoming==nil,savedCoarseJobs.isEmpty,pendingCoarseCutoffs.isEmpty,
              !hasRunningCoarseRefinement,!hasPendingTranscriptionWork,work.running==nil,!work.pending.isEmpty,
              !Credential.offline || savedVoiceRecognitionExecutorOverride != nil else{return}
        for reader in [self,historyReader].compactMap({$0}) {
            if let id=reader.currentCacheID,let ticket=work.pending[id],reader.activeSession==ticket.session,
               reader.savedVoicePass.map({reader.savedVoiceRecognitionJob.isCurrent($0.token)}) != true {
                reader.scheduleSavedVoiceRecognition()
            }
        }
        let shown=Set(([currentCacheID,historyReader?.currentCacheID]+retiringReaders.map{$0.reader.currentCacheID}).compactMap{$0})
        guard !savedVoiceRecognitionJob.busy,historyReader?.savedVoiceRecognitionJob.busy != true,
              !unfinishedRebuildBusy,let id=work.pending.keys.sorted().first(where:{!shown.contains($0)}),let ticket=work.pending[id],
              let store=voiceprintService?.store else{return}
        let folder=recoveryBase().appendingPathComponent(id),job=work.job,token=job.reserve()
        work.running=ticket
        let queue=cacheWriteQueue
        let finish:(String)->Void = { [weak self] outcome in
            guard job.isCurrent(token) else{return}
            do {try job.commitIfCurrent(token){try ticket.settle(folder,outcome)}}
            catch {NSLog("zaichang-local-voice: receipt not saved")}
            DispatchQueue.main.async { [weak self] in
                guard let self,job.isCurrent(token) else{return}
                work.finish(ticket)
                if outcome=="matched" {
                    self.refreshLibraryParticipantSummary(id)
                    if self.contextPublisher != nil {
                        work.contextRefreshIDs.insert(id)
                        self.unfinishedRebuildTried.remove(id)
                        self.rebuildUnfinishedMeetings()
                    }
                }
                self.drainDeferredVoice()
            }
        }
        queue.async { [weak self] in
            guard job.isCurrent(token) else{return}
            do {
                guard try SavedVoiceTicket.read(folder)==ticket else{throw Failure(code:"saved_voice_receipt_changed")}
                guard let snapshot=try SavedVoiceSnapshot.prepare(folder:folder,session:ticket.session,domain:store.domain),
                      let archive=try store.load(),!archive.people.isEmpty || !snapshot.manual.isEmpty else{finish("unmatched");return}
                let request=snapshot.request
                guard let object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(request)) as? [String:Any] else{throw Failure(code:"saved_voice_request_invalid")}
                let completed:(UUID,Result<Data,Error>)->Void={returned,output in
                    queue.async {
                        guard token==returned,job.isCurrent(token) else{return}
                        do {
                            let result=try JSONDecoder().decode(SavedVoiceRecognitionResult.self,from:output.get())
                            guard result.inputHashes[SpeakerRefinementArtifact.filename]==ticket.fingerprint else{throw Failure(code:"saved_voice_projection_changed")}
                            try SavedVoiceRecognition.validate(result,request:request)
                            let changed=try snapshot.merged(result:result,archive:archive)
                            guard let changed else{finish("unmatched");return}
                            // Recheck the bank, projection, names and ticket at the write boundary.
                            guard try store.load()?.revision==archive.revision else{throw Failure(code:"saved_voice_archive_changed")}
                            try SavedVoiceRecognition.validate(result,request:request)
                            try job.commitIfCurrent(token) {
                                guard try SavedVoiceTicket.read(folder)==ticket,try SavedVoiceSnapshot.readNames(folder)==snapshot.original else{throw Failure(code:"saved_voice_names_changed")}
                                try SavedVoiceTicket.write(changed,to:folder.appendingPathComponent("session-names.json"))
                            }
                            finish("matched")
                        }catch{finish("failed")}
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self,job.isCurrent(token),work.running==ticket else{return}
                    guard !self.savedVoiceRecognitionBlocksHistory,!self.meetingDeletionBusy,!self.libraryOpenJob.busy,
                          self.currentCacheID != id,self.historyReader?.currentCacheID != id,self.savedCoarseJobs.isEmpty else{work.cancel();return}
                    if let injected=self.savedVoiceRecognitionExecutorOverride {injected(request,token,completed)}
                    else {
                        let model=URL(fileURLWithPath:self.root).appendingPathComponent("native/local-embedding-install/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx")
                        job.startProcess(request:object,executable:self.captureExecutableURL,arguments:["--saved-voice-recognition",model.path],maximumInput:65536,reservedToken:token,done:completed)
                    }
                }
            } catch {finish("failed")}
        }
    }
}

// A real embedded history reader deliberately uses preview rendering to avoid
// capture/startup effects. That rendering flag must not disable saved matching.
func savedVoiceRecognitionEligible(offline:Bool,preview:Bool,history:Bool,fixtureExecutor:Bool)->Bool {
    (!offline || fixtureExecutor) && (!preview || history)
}

extension Delegate {
    // A paused capture helper remains alive for resume, so recordingBusy stays
    // true. It must not block matching a different, already saved meeting.
    var savedVoiceRecognitionBlocksHistory:Bool {
        if phase.phase == .paused {
            return quitting || preparingModels || processingAudio || resumeBusy ||
                credentialReadJob.waiting || newMeetingRequested ||
                recordingControlInFlight != nil || hasPendingTranscriptionWork
        }
        return quitting || recordingBusy
    }
    private func applySavedVoiceMatches(_ values:[SessionSpeakerKey:VoiceprintRecommendation],conflicts:Set<SessionSpeakerKey>,keys:[SessionSpeakerKey],decided:Set<SessionSpeakerKey>,saved:((Bool)->Void)?=nil) {
        var changed=false
        for key in keys {
            guard decided.contains(key) else{continue}
            voiceprintCandidates[key]=values[key]
            changed=naming.reconcileAutoVoiceprint(key:key,candidate:values[key],conflictingEvidence:conflicts.contains(key)) || changed
        }
        if changed {
            persistSessionNames {result in if case .success=result {saved?(true)}else{saved?(false)}}
            markAllTranscriptParentsDirty();reloadLibraryAfterVoiceprintNameWrite(onlyThisMeeting:true)
        } else {saved?(true)}
        for key in keys {refreshVoiceprintHeading(key)}
    }
    func scheduleSavedVoiceRecognition() {
        guard !contextProjectionOnly,!quitting,savedVoiceRecognitionEligible(offline:Credential.offline,preview:previewRenderOnly,history:isHistoryReader,fixtureExecutor:savedVoiceRecognitionExecutorOverride != nil),
              [.paused,.stopped,.failed].contains(phase.phase),!sessionLocalOnly,
              !isHistoryReader || !voiceprintManagementOwner.savedVoiceRecognitionBlocksHistory,
              let cache=currentCacheID,UUID(uuidString:cache) != nil,let session=activeSession else{return}
        guard !resumeBusy,recordingControlInFlight != "resume",
              isHistoryReader || (!processingAudio && !hasPendingTranscriptionWork) else{return}
        // Revisit the reader when capture pauses / finishes draining. Merely
        // opening it during capture must not leave it permanently unprocessed.
        if !isHistoryReader {historyReader?.scheduleSavedVoiceRecognition()}
        let owner=voiceprintManagementOwner
        if owner.voiceprintService==nil {owner.configureVoiceprintRecommendations()}
        guard let service=owner.voiceprintService else{return}
        let continuousLearning=VoiceprintLearningPolicy().isEnabled
        // Named groups stay in: they are what the same voice elsewhere in this
        // meeting is compared with, and what learning reads when it is on.
        let keys=naming.savedVoiceKeys(session:session)
        guard !keys.isEmpty else{return}
        if continuousLearning,naming.extendSpeakerConfirmations(session:session) {persistSessionNames()}
        if let pass=savedVoicePass,pass.cacheID==cache,pass.session==session,
           pass.generation==meetingDocumentGeneration,pass.revision==naming.correctionRevision,
           savedVoiceRecognitionJob.isCurrent(pass.token) {return}
        if owner.deferredVoice.running?.cacheID==cache {owner.deferredVoice.cancel()}
        let manualNames=manualSpeakerNames,shown=naming.shownAutoNames(session:session)
        let job=savedVoiceRecognitionJob,token=job.reserve(),generation=meetingDocumentGeneration,revision=naming.correctionRevision
        savedVoicePass=(cache,session,generation,revision,token)
        let request=SavedVoiceRecognitionRequest(folder:recoveryBase().appendingPathComponent(cache).path,session:session,inputKind:Credential.offline ? "synthetic_model_output":"consented_live_audio",keys:keys,sampleLimit:24)
        service.profiles { [weak self] archive,error in
            guard let self,job.isCurrent(token),self.activeSession==session,self.currentCacheID==cache else{return}
            owner.voiceprintSuggestionArchive=archive
            self.naming.validateVoiceprintArchive(archive)
            self.markAllTranscriptParentsDirty()
            let hasManualLabels=keys.contains{key in self.naming.segmentIDs(for:key).contains{self.naming.name(segment:$0) != nil}}
            guard (archive.map{!$0.people.isEmpty} ?? false) || hasManualLabels else{
                job.cancel();self.savedVoicePass=nil
                if let error {self.voiceprintStatus=error}
                let pending=owner.deferredVoice.pending[cache]
                self.settleVisibleVoice(cache,session:session,hash:pending?.fingerprint,outcome:error==nil ? "unmatched":"failed")
                owner.drainDeferredVoice();return
            }
            self.voiceprintStatus="正在本机识别已保存的声音…";self.refreshOpenSpeakerReview()
            let completed:(UUID,Result<Data,Error>)->Void = { [weak self] returned,value in
                guard let self else{return}
                self.cacheWriteQueue.async {
                    guard job.isCurrent(returned) else{return}
                    do {
                        let result=try JSONDecoder().decode(SavedVoiceRecognitionResult.self,from:value.get())
                        try SavedVoiceRecognition.validate(result,request:request)
                        guard job.isCurrent(returned) else{return}
                        service.recognizeSaved(result,manualNames:manualNames,shown:shown) { [weak self] values,conflicts,decided in
                            guard let self,job.isCurrent(returned),!self.quitting,
                                  self.activeSession==session,self.currentCacheID==cache,self.meetingDocumentGeneration==generation,
                                  [.paused,.stopped,.failed].contains(self.phase.phase) else{return}
                            self.savedVoicePass=nil
                            guard self.naming.correctionRevision==revision else{
                                if owner.deferredVoice.retryChangedRevision(cache) {self.scheduleSavedVoiceRecognition()}
                                return
                            }
                            self.applySavedVoiceMatches(values,conflicts:conflicts,keys:keys,decided:decided) { [weak self] ok in
                                guard let self else{return}
                                self.settleVisibleVoice(cache,session:session,hash:result.inputHashes[SpeakerRefinementArtifact.filename],
                                    outcome:ok ? (values.isEmpty ? "unmatched":"matched"):"failed")
                                owner.drainDeferredVoice()
                            }
                            self.voiceprintStatus=values.isEmpty ? (result.skipped>0 ? "部分声音证据不可用，暂未识别出已有姓名。":"暂未识别出已有姓名，可确认后记住声音。"):
                                "已识别有把握的发言；其余发言可按需确认。"
                            self.refreshOpenSpeakerReview()
                            if continuousLearning {
                                let writes=self.cacheWriteQueue,enrollmentRevision=self.naming.correctionRevision
                                service.learnSaved(result:result,folder:URL(fileURLWithPath:request.folder),job:job,token:returned,commitGate:{replace in try writes.sync(execute:replace)}) { [weak self] outcome in
                                    guard let self,job.isCurrent(returned),self.activeSession==session,self.currentCacheID==cache,
                                          self.meetingDocumentGeneration==generation,self.naming.correctionRevision==enrollmentRevision else{return}
                                    switch outcome {
                                    case .success(let rows):
                                        let statuses=rows.compactMap{$0["status"] as? String}
                                        if !statuses.isEmpty && statuses.allSatisfy({$0=="rejected" || $0=="session_capacity"}) {
                                            self.voiceprintStatus="姓名已保存；声音记忆未更新，请重新打开录音重试。"
                                        }
                                        // A bank revision invalidates restored per-span metadata.
                                        // Re-score the already extracted features, without reading audio again.
                                        if !rows.isEmpty {
                                            let rematchRevision=self.naming.correctionRevision
                                            service.recognizeSaved(result,manualNames:manualNames,shown:self.naming.shownAutoNames(session:session)) { [weak self] updated,updatedConflicts,updatedKeys in
                                                guard let self,job.isCurrent(returned),self.activeSession==session,self.currentCacheID==cache,
                                                      self.meetingDocumentGeneration==generation,self.naming.correctionRevision==rematchRevision,
                                                      [.paused,.stopped,.failed].contains(self.phase.phase) else{return}
                                                self.applySavedVoiceMatches(updated,conflicts:updatedConflicts,keys:keys,decided:updatedKeys)
                                                self.refreshOpenSpeakerReview()
                                            }
                                        }
                                    case .failure:
                                        self.voiceprintStatus="姓名已保存；声音记忆未更新，请重新打开录音重试。"
                                    }
                                    self.refreshOpenSpeakerReview()
                                }
                            }
                        }
                    }catch {
                        DispatchQueue.main.async { [weak self] in
                            guard let self,job.isCurrent(returned),self.activeSession==session,self.currentCacheID==cache else{return}
                            self.savedVoicePass=nil
                            if !self.hasRunningCoarseRefinement {
                                self.settleVisibleVoice(cache,session:session,hash:owner.deferredVoice.pending[cache]?.fingerprint,outcome:"failed")
                                owner.drainDeferredVoice()
                            }
                            self.voiceprintStatus="本机声音识别暂未完成，可重新打开录音重试。";self.refreshOpenSpeakerReview()
                        }
                    }
                }
            }
            do {
                let object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(request)) as! [String:Any]
                if let injected=self.savedVoiceRecognitionExecutorOverride {injected(request,token,completed)}
                else {job.startProcess(request:object,executable:owner.captureExecutableURL,arguments:["--saved-voice-recognition",URL(fileURLWithPath:owner.root).appendingPathComponent("native/local-embedding-install/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx").path],maximumInput:65536,reservedToken:token,done:completed)}
            }catch{completed(token,.failure(error))}
        }
    }
}
