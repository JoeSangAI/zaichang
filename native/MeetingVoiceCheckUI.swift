import Foundation

/// Runs the voice check (MeetingVoiceCheck) on this Mac: when a finished
/// meeting is opened, after its voices are reconciled, a few seconds after the
/// user names a line, and while recording at most every two minutes as new
/// lines arrive (cached windows keep that to the new speech). Never while a
/// tidy-up runs; a newer request replaces an older one. The result is derived
/// and only shown for the names it was made for.
extension Delegate {
    func scheduleVoiceCheck(delay:Double=3) {
        guard !contextProjectionOnly else{return}
        voiceCheckPending?.cancel()
        let work=DispatchWorkItem{[weak self] in self?.startVoiceCheck()}
        voiceCheckPending=work
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }

    /// A final line arrived while recording: check the voices again once the
    /// last live check is old enough. Throttled; never queues a backlog.
    func noteLiveVoiceCheckActivity() {
        guard liveVoiceCheck,voiceCheckAllowed,voiceCheckPending==nil,voiceCheckRunning==nil,
              Date().timeIntervalSince(lastLiveVoiceCheck)>=MeetingVoiceCheck.liveInterval else{return}
        scheduleVoiceCheck(delay:1)
    }

    private var liveVoiceCheck:Bool {!isHistoryReader && [.recording,.paused].contains(phase.phase)}

    func cancelVoiceCheck() {
        voiceCheckPending?.cancel();voiceCheckPending=nil
        voiceCheckJob.cancel();voiceCheckRunning=nil
    }

    private func showVoiceCheck(_ names:[String:String]) {
        guard names != naming.appliedVoiceChecks else{return}
        naming.applyVoiceChecks(names)
        markAllTranscriptParentsDirty();renderText();updateUI()
        refreshSpeakerStrip(force:true);refreshOpenSpeakerReview()
    }

    private var voiceCheckAllowed:Bool {
        guard !quitting,!Credential.offline,!previewRenderOnly || isHistoryReader,!hasRunningCoarseRefinement else{return false}
        if isHistoryReader {return !voiceprintManagementOwner.savedVoiceRecognitionBlocksHistory}
        if liveVoiceCheck {return child != nil && !resumeBusy && recordingControlInFlight==nil}
        return [.stopped,.failed].contains(phase.phase) && !recordingBusy && !resumeBusy && !processingAudio && !hasPendingTranscriptionWork
    }

    private func startVoiceCheck() {
        voiceCheckPending=nil
        guard voiceCheckAllowed,let cache=currentCacheID,UUID(uuidString:cache) != nil,let session=activeSession else{return}
        let folder=recoveryBase().appendingPathComponent(cache,isDirectory:true),job=voiceCheckJob,live=liveVoiceCheck
        if live {lastLiveVoiceCheck=Date()}
        let model=URL(fileURLWithPath:root).appendingPathComponent("native/local-embedding-install/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx")
        let executable=captureExecutableURL
        cacheWriteQueue.async { [weak self] in
            // Already checked for these names (perhaps while a tidy-up ran):
            // show the saved result instead of computing it again.
            if !live,!MeetingVoiceCheck.isStale(directory:folder,session:session) {
                guard let names=try? Data(contentsOf:folder.appendingPathComponent("session-names.json")) else{return}
                let saved=MeetingVoiceCheck.load(directory:folder,session:session,namesData:names)
                DispatchQueue.main.async { [weak self] in
                    guard let self,self.currentCacheID==cache,self.activeSession==session,!self.hasRunningCoarseRefinement else{return}
                    self.showVoiceCheck(saved)
                }
                return
            }
            guard let names=try? Data(contentsOf:folder.appendingPathComponent("session-names.json")),
                  let object=(try? JSONSerialization.jsonObject(with:names)) as? [String:Any],
                  !MeetingVoiceCheck.pinnedNames(object).isEmpty || !live,
                  let digest=MeetingVoiceCheck.namesDigest(object) else{return}
            DispatchQueue.main.async { [weak self] in
                guard let self,self.voiceCheckAllowed,self.currentCacheID==cache,self.activeSession==session else{return}
                // A save that left the user's names unchanged must not restart
                // a long check already running for exactly these names.
                // The check after recording is a different job from a live one.
                let scope=cache+":"+digest+(live ? ":live":"")
                if self.voiceCheckRunning==scope,job.busy || job.waiting {return}
                self.voiceCheckRunning=scope
                NSLog("zaichang-voice-check: start cache=%@ live=%d",cache,live ? 1:0)
                job.startProcess(request:["folder":folder.path,"session":session,"live":live],executable:executable,
                                 arguments:["--voice-check",model.path],maximumInput:65536,maximumOutput:8*1024*1024) { [weak self] returned,result in
                    guard let self else{return}
                    self.cacheWriteQueue.async {
                        guard job.isCurrent(returned) else{return}
                        func failed(_ reason:String) {
                            NSLog("zaichang-voice-check: failed cache=%@ reason=%@",cache,reason)
                            DispatchQueue.main.async { [weak self] in
                                guard let self,job.isCurrent(returned),self.currentCacheID==cache,self.activeSession==session else{return}
                                if self.voiceCheckRunning==scope {self.voiceCheckRunning=nil}
                                // A live check simply tries again with the next lines.
                                if live {return}
                                self.voiceprintStatus="会后按声音核对发言人没有完成（\(reason)），重新打开这场会会再试。"
                                self.refreshOpenSpeakerReview()
                            }
                        }
                        let data:Data
                        switch result {
                        case .success(let value):data=value
                        case .failure(let error):
                            failed(error as? SpeakerRefinementJobError == .timeout ? "超时":(error as? Failure)?.code ?? String(describing:error));return
                        }
                        guard let checked=try? MeetingVoiceCheck.validated(data,session:session,cacheID:cache) else{failed("结果无效");return}
                        // Names changed while it ran: this result is for old names. Release
                        // the slot (a stuck slot stopped every later live check, 2026-12-01)
                        // and check again at once; cached windows make that quick.
                        guard let names=try? Data(contentsOf:folder.appendingPathComponent("session-names.json")),
                              let object=(try? JSONSerialization.jsonObject(with:names)) as? [String:Any],
                              MeetingVoiceCheck.namesDigest(object)==checked.digest else{
                            NSLog("zaichang-voice-check: names changed while checking cache=%@ live=%d",cache,live ? 1:0)
                            DispatchQueue.main.async { [weak self] in
                                guard let self,job.isCurrent(returned),self.voiceCheckRunning==scope else{return}
                                self.voiceCheckRunning=nil
                                if live {self.lastLiveVoiceCheck=Date.distantPast;self.noteLiveVoiceCheckActivity()}
                            }
                            return
                        }
                        do {try MeetingVoiceCheck.write(data,directory:folder)} catch {failed("无法保存");return}
                        NSLog("zaichang-voice-check: saved cache=%@ live=%d lines=%ld",cache,live ? 1:0,checked.names.count)
                        DispatchQueue.main.async { [weak self] in
                            guard let self,job.isCurrent(returned),self.currentCacheID==cache,self.activeSession==session else{return}
                            if self.voiceCheckRunning==scope {self.voiceCheckRunning=nil}
                            // Saved either way; shown after a tidy-up that started meanwhile.
                            guard !self.hasRunningCoarseRefinement else{return}
                            self.showVoiceCheck(checked.names)
                        }
                    }
                }
            }
        }
    }
}
