import AppKit

@MainActor func startupFlowChecks(directory:URL) async throws->[String:Any] {
    guard Credential.offline,directory.path.contains("/.runtime/") else{throw Failure(code:"startup_fixture_scope")}
    _=NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    var checks:[String]=[],views:[Delegate]=[]
    func check(_ ok:Bool,_ key:String)throws {guard ok else{throw Failure(code:key)};checks.append(key)}
    func wait(_ done:()->Bool)async throws {let end=Date().addingTimeInterval(5);while !done(),Date()<end{try await Task.sleep(nanoseconds:10_000_000)};guard done() else{throw Failure(code:"startup_fixture_timeout")}}
    func owner()->Delegate {
        let v=Delegate();v.previewRenderOnly=true;v.applicationDidFinishLaunching(Notification(name:NSApplication.didFinishLaunchingNotification));v.recoveryRootOverride=directory;v.qaStore=nil;views.append(v);return v
    }
    func captured(_ v:Delegate,_ request:[String:Any],warm:Bool=false,incoming:CallPromptCapture?=nil)throws->String {
        let id=UUID().uuidString,session="one-click-"+id,folder=directory.appendingPathComponent(id)
        let store=try RecordingJournal(directory:folder,track:"mic",freeSpace:{1_000_000_000})
        try store.enqueue(Data(repeating:0x29,count:3200),at:1);store.finish();store.wait()
        try JSONSerialization.data(withJSONObject:["session":session,"cache_id":id,"bundle":request["bundle"]!,"fixture":true,"audio_is_synthetic":true]).write(to:folder.appendingPathComponent("meeting.json"))
        let started:[String:Any]=["type":"started","session":session,"cache_id":id,"mode":request["local_only"] as? Bool==true ? "local_only":"cloud","capture":false,"mock":true,"audio_frames_received":true]
        let speaker=["type":"speaker_model","state":warm ? "ready":"loading","track":"mic"]
        if let incoming {
            let line=try JSONSerialization.data(withJSONObject:started)+Data([10])
            let observe={ [weak v,weak incoming] in
                guard let v,let incoming else{return}
                v.inspectPendingCall(incoming)
            }
            _=incoming.hold(Data(line.prefix(7)),observe:observe)
            v.inspectPendingCall(incoming)
            try check(incoming.session==nil,"partial_worker_frame_does_not_claim_recording")
            _=incoming.hold(Data(line.dropFirst(7))+(try JSONSerialization.data(withJSONObject:speaker))+Data([10]),observe:observe)
        } else {v.receive(started);v.receive(speaker)}
        v.mockStopHandler={v.receive(["type":"stopped","session":session,"reason":"user_stop","transcription_complete":false])}
        return id
    }
    let cloud=owner();var cloudRequests:[[String:Any]]=[],cloudReads=0,coldID:String?,workerFailure:Error?
    cloud.startupCredentialFixture={cloudReads+=1;return "synthetic-key"}
    cloud.startupWorkerFixture={r in cloudRequests.append(r);do{coldID=try captured(cloud,r)}catch{workerFailure=error}}
    try check(cloud.phase.phase == .idle && cloudRequests.isEmpty && cloudReads==0 && cloud.sheet.sheetParent==nil && NSApp.modalWindow==nil,"open_is_ready_without_capture_credential_read_or_modal")
    cloud.action.performClick(nil);try await wait{!cloud.credentialReadJob.waiting};if let error=workerFailure{throw error}
    try check(cloudRequests.count==1 && cloudReads==1 && cloud.phase.phase == .recording && cloud.sheet.sheetParent==nil && NSApp.modalWindow==nil,"one_click_cold_cloud_starts_without_app_confirmation")
    try check(cloud.speakerLoading && cloud.heading.stringValue.contains("录音中"),"cold_model_loading_does_not_gate_recording")
    try check(try Data(contentsOf:directory.appendingPathComponent(coldID!).appendingPathComponent("mic-000000.pcm")).count==3200,"cold_started_status_follows_saved_synthetic_pcm")
    let request=cloudRequests[0]
    try check(request["cloud_session_confirmed"] as? Bool==true && request["user_launch_confirmed"] as? Bool==true && request["source_scope_confirmed"] as? Bool==true && request["bundle"] as? String=="*system*" && request["mic_enabled"] as? Bool==true && request["cloud_budget_yuan"]==nil,"one_click_preserves_dual_scope_without_monetary_cap")
    cloud.beginRecordingModeFlow();try check(cloudRequests.count==1,"duplicate_start_request_cannot_launch_a_second_worker")
    cloud.end()
    var warmID:String?;cloud.startupWorkerFixture={r in cloudRequests.append(r);do{warmID=try captured(cloud,r,warm:true)}catch{workerFailure=error}}
    cloud.newButton!.performClick(nil);try await wait{!cloud.newMeetingRequested && cloud.phase.phase == .idle}
    try check(cloudRequests.count==1 && cloudReads==1 && cloud.currentCacheID==nil,"new_dialog_waits_for_explicit_start_without_credentials_or_capture")
    cloud.action.performClick(nil);try await wait{cloudRequests.count==2 && !cloud.credentialReadJob.waiting};if let error=workerFailure{throw error}
    try check(cloudRequests.count==2 && cloud.phase.phase == .recording && !cloud.speakerLoading && warmID != coldID,"one_click_warm_start_creates_one_distinct_meeting")
    try check(FileManager.default.fileExists(atPath:directory.appendingPathComponent(coldID!).appendingPathComponent("mic-000000.pcm").path),"warm_start_keeps_previous_session_audio")

    let missing=owner();var missingRequests:[[String:Any]]=[];missing.startupCredentialFixture={nil};missing.startupWorkerFixture={missingRequests.append($0)}
    missing.action.performClick(nil);try await wait{!missing.credentialReadJob.waiting}
    try check(missing.phase.phase == .failed && missingRequests.isEmpty && missing.action.isEnabled && missing.sheet.sheetParent==nil,"missing_key_shows_retryable_inline_failure_without_capture_or_modal")
    missing.setRecordingMode(localOnly:true);missing.action.performClick(nil)
    try check(missingRequests.count==1 && missingRequests[0]["local_only"] as? Bool==true && missingRequests[0]["key"] as? String=="" && missingRequests[0]["local_max_seconds"] as? Int==7200,"selected_local_mode_starts_in_one_click_without_cloud_key")

    let denied=owner();var deniedRequests=0;denied.startupCredentialFixture={"synthetic-key"};denied.startupWorkerFixture={_ in deniedRequests+=1;denied.receive(["type":"error","code":"microphone_permission_denied"])}
    denied.action.performClick(nil);try await wait{!denied.credentialReadJob.waiting}
    try check(denied.phase.phase == .failed && deniedRequests==1 && denied.action.isEnabled && !denied.heading.stringValue.contains("录音中"),"permission_denial_remains_a_real_retryable_blocker")
    denied.startupWorkerFixture={_ in deniedRequests+=1};denied.mockStopHandler={denied.receive(["type":"stopped","reason":"user_stop"])};denied.action.performClick(nil);try await wait{!denied.credentialReadJob.waiting}
    try check(denied.phase.phase == .connecting && !denied.heading.stringValue.contains("录音中"),"pending_first_permission_cannot_claim_recording_or_frames")
    denied.action.performClick(nil);try check(denied.phase.phase == .stopped,"permission_wait_start_can_be_cancelled")

    let blocked=owner();let gate=DispatchSemaphore(value:0);var blockedRequests=0
    blocked.startupCredentialFixture={_ = gate.wait(timeout:.now()+3);return "synthetic-key"};blocked.startupWorkerFixture={_ in blockedRequests+=1}
    blocked.action.performClick(nil);try check(blocked.credentialReadJob.waiting && blocked.action.isEnabled,"credential_wait_keeps_cancel_action_enabled")
    blocked.beginRecordingModeFlow();try check(blockedRequests==0,"duplicate_click_during_credential_read_cannot_start")
    blocked.action.performClick(nil);gate.signal();try await wait{!blocked.credentialReadJob.busy}
    try check(blockedRequests==0 && blocked.phase.phase == .stopped,"cancelled_credential_result_cannot_later_start_recording")
    blocked.startupCredentialFixture={"synthetic-key"};blocked.action.performClick(nil);try await wait{!blocked.credentialReadJob.waiting}
    try check(blockedRequests==1 && blocked.phase.phase == .connecting,"cancelled_start_can_retry_once_without_new_confirmation")

    let failed=owner();var failedRequests=0,fail=true;failed.startupCredentialFixture={"synthetic-key"};failed.startupWorkerFixture={r in failedRequests+=1;if fail{failed.receive(["type":"error","code":"capture_cache_write_failed"])}else{do{_ = try captured(failed,r)}catch{workerFailure=error}}}
    failed.action.performClick(nil);try await wait{!failed.credentialReadJob.waiting}
    try check(failed.phase.phase == .failed && failed.action.isEnabled && failed.currentCacheID==nil,"storage_start_failure_does_not_claim_recording")
    fail=false;failed.action.performClick(nil);try await wait{!failed.credentialReadJob.waiting};if let error=workerFailure{throw error}
    try check(failedRequests==2 && failed.phase.phase == .recording,"failed_start_retries_in_one_click")

    let budget=owner();var budgetRequests:[[String:Any]]=[];budget.startupCredentialFixture={"synthetic-key"};budget.startupWorkerFixture={r in budgetRequests.append(r);budget.receive(["type":"error","code":"audio_budget_limit"])}
    budget.action.performClick(nil);try await wait{!budget.credentialReadJob.waiting}
    try check(budget.phase.phase == .failed && budgetRequests.count==1 && budgetRequests[0]["cloud_budget_yuan"]==nil && budget.currentCacheID==nil,"provider_limit_failure_stops_without_automatic_retry")
    try await Task.sleep(nanoseconds:50_000_000);try check(budgetRequests.count==1,"budget_failure_does_not_auto_retry_or_recharge")

    // A real WeChat call was offered during auto-save of the previous
    // conversation. Hold the library busy for the entire handoff: readiness
    // must depend on saving this document, not waiting for the whole library.
    let call=owner()
    let signal=CallPromptObservation(bundleID:"com.tencent.xinWeChat",executablePath:nil,input:true,output:true)
    let start=CallPromptRequest(action:.start,kind:.wechat)
    var callCount=0,priorID:String?,callID:String?
    call.callPromptActivityFixture={[signal]}
    call.startupCredentialFixture=cloud.startupCredentialFixture
    call.startupHandoffFixture={ request,incoming in
        callCount+=1
        do {callID=try captured(call,request,warm:true,incoming:incoming)}catch{workerFailure=error}
    }
    call.startupWorkerFixture={ request in
        callCount+=1
        do {
            let id=try captured(call,request,warm:true)
            if callCount==1 {priorID=id}else{callID=id}
        } catch {workerFailure=error}
    }
    call.setRecordingMode(localOnly:true)
    call.beginRecordingModeFlow()
    guard let firstID=priorID else{throw Failure(code:"previous_call_missing")}
    call.end()
    let oldFolder=directory.appendingPathComponent(firstID)
    let oldSound=oldFolder.appendingPathComponent("mic-000000.pcm")
    let oldBytes=try Data(contentsOf:oldSound)
    call.libraryJob.busy=true
    let saveGate=DispatchSemaphore(value:0)
    call.cacheWriteQueue.async{_=saveGate.wait(timeout:.now()+10)}
    call.performCallAction(start)
    try await wait{call.callLaunch?.incoming?.session != nil || call.callLaunch==nil}
    try check(callCount==2 && call.currentCacheID==firstID && call.newMeetingSaveInFlight &&
              call.callLaunch?.incoming?.session != nil && call.activeSession != call.callLaunch?.incoming?.session,
              "new_audio_starts_under_previous_save_barrier")
    call.performCallAction(start.followup(.cancel))
    call.performCallAction(start)
    try check(callCount==2 && call.callLaunch?.incoming?.stopping==false,"no_duplicate_or_hangup_during_handoff")
    saveGate.signal()
    try await wait{call.callLaunch?.session != nil || call.callLaunch==nil}
    if let error=workerFailure {throw error}
    try check(callCount==2 && call.phase.phase == .recording && call.libraryJob.busy &&
              callID != nil && callID != firstID && call.activeSession==call.callLaunch?.session,
              "new_call_records_before_library_finishes")
    let before=try Data(contentsOf:oldSound)
    try check(oldBytes==before && FileManager.default.fileExists(atPath:oldFolder.appendingPathComponent("meeting-lifecycle.json").path),
              "new_call_keeps_previous_audio_and_lifecycle")
    let previous=try cachedMeeting(in:directory,id:firstID,recoverInterrupted:false)
    let invalid=try cachedMeeting(in:directory,id:"../"+firstID)
    try check(previous?.id==firstID && invalid==nil,"direct_meeting_lookup_is_scoped")
    func receivedCallSource(_ bundle:String,_ state:String) {
        call.receive(["type":"audio_source","session":call.activeSession!,"source_id":"app-0000000000000001-g1",
                      "state":state,"bundle_id":bundle])
    }
    receivedCallSource("com.tencent.xinWeChat","detected")
    receivedCallSource("com.alibaba.DingTalkMac","receiving")
    try check(call.callLaunch?.callAudioReady==false,"other_apps_or_discovery_are_not_call_audio")
    receivedCallSource("com.tencent.xinWeChat","receiving")
    try check(call.callLaunch?.callAudioReady==true,"call_confirmation_matches_the_expected_source")
    receivedCallSource("com.tencent.xinWeChat","inactive")
    try check(call.callLaunch?.callAudioReady==false,"retired_track_cannot_claim_call_audio")
    call.libraryJob.busy=false
    call.performCallAction(start.followup(.cancel))
    call.performCallAction(CallPromptRequest(action:.stop,kind:.wechat))
    try check(call.phase.phase == .recording,"hangup_or_unrelated_stop_does_not_end_recording")
    call.performCallAction(start.followup(.stop))
    try check(call.phase.phase == .stopped && call.callLaunch==nil,"matching_stop_ends_only_its_recording")
    // Real failed timing: a fresh click got to the worker at +13.866s.
    // At +15.007s it was still within the worker startup budget.
    let origin=Date()
    let race=CallPromptLaunch(CallPromptRequest(action:.start,kind:.dingtalk,requestedAt:origin))
    let overdue=origin.addingTimeInterval(15.007)
    try check(race.expired(at:overdue,uptime:15.007),"stale_click_does_not_authorize_another_call")
    race.submitted=13.866
    try check(!race.expired(at:overdue,uptime:15.007) && race.expired(at:overdue,uptime:28.867),
              "previous_save_does_not_consume_worker_timeout")

    let startedTiming=race.timing("worker",at:origin.addingTimeInterval(1))
    _=race.timing("capturing",at:origin.addingTimeInterval(2))
    let savedTiming=race.timing("attached",at:origin.addingTimeInterval(19))
    try check(startedTiming["stage"] as? String=="starting" && savedTiming["stage"] as? String=="capturing" &&
              savedTiming["elapsed_ms"] as? Int==2000 && (savedTiming["stages_ms"] as? [String:Int])?["attached"]==19000,
              "handoff_preserves_first_frame_for_health")

    // Repeat a DingTalk click while the previous recorder is paused, then
    // deliberately keep its processing worker alive after its taps close.
    let ding=owner()
    let dingSource=CallPromptObservation(bundleID:"5ZSL2CJU2T.com.dingtalk.meeting",executablePath:nil,input:true,output:true)
    var starts=0,finishes=0,secondID:String?
    ding.callPromptActivityFixture={[dingSource]}
    ding.startupCredentialFixture=cloud.startupCredentialFixture
    ding.startupWorkerFixture={ request in
        do {_=try captured(ding,request,warm:true)}catch{workerFailure=error}
    }
    ding.startupHandoffFixture={ request,incoming in
        starts+=1
        do {
            try check(request["cloud_session_confirmed"] as? Bool==true && request["bundle"] as? String=="*system*" &&
                      request["resume_cache_id"]==nil && request["append_capture_cache_id"]==nil,
                      "new_call_keeps_cloud_mode_without_appending")
            secondID=try captured(ding,request,warm:true,incoming:incoming)
        }catch{workerFailure=error}
    }
    ding.setRecordingMode(localOnly:false)
    ding.beginRecordingModeFlow()
    try await wait{ding.currentCacheID != nil}
    guard let original=ding.activeSession,let originalID=ding.currentCacheID else{throw Failure(code:"ding_document_missing")}
    let oldWorker=ding.workerGeneration
    ding.child=Process() // unscheduled, no executable or audio access
    ding.phase.phase = .paused
    ding.mockStopHandler={finishes+=1}
    let dingRequest=CallPromptRequest(action:.start,kind:.dingtalk)
    ding.performCallAction(dingRequest)
    try await wait{ding.callLaunch?.incoming?.credentialJob.busy != true}
    try check(starts==0 && finishes==1 && ding.phase.phase == .stopping,"finish_previous_pause_without_double_capture")
    let release:[String:Any]=["type":"capture_stopped","session":original,"capture_gate":"closed","upload_gate":"draining_saved_audio","capture":false,"capture_released":true,"reason":"user_finish"]
    ding.receive(release,workerID:UUID())
    ding.receive(release.merging(["session":UUID().uuidString]){_,b in b},workerID:oldWorker)
    ding.receive(release.merging(["capture_released":false]){_,b in b},workerID:oldWorker)
    try check(starts==0 && ding.callReleasedGeneration != oldWorker,"mismatched_or_unreleased_worker_cannot_transfer")
    ding.receive(release,workerID:oldWorker)
    ding.receive(["type":"processing_started","session":original],workerID:oldWorker)
    try await wait{ding.callLaunch?.incoming?.session != nil || ding.callLaunch==nil}
    if let error=workerFailure {throw error}
    try check(starts==1 && secondID != originalID && ding.currentCacheID==originalID && ding.activeSession==original &&
              ding.callLaunch?.incoming?.stopping==false && ding.processingAudio &&
              ding.heading.stringValue.contains("新通话录音中") && ding.action.isEnabled,
              "ding_audio_before_previous_asr_finishes")
    ding.performCallAction(dingRequest.followup(.cancel))
    ding.performCallAction(CallPromptRequest(action:.stop,kind:.dingtalk))
    try check(starts==1 && ding.callLaunch?.incoming?.stopping==false,"ding_pending_stop_scoped_to_click")
    // Fail a genuine file write against the isolated QA folder. The new
    // journal must survive, and retrying the save must not start another worker.
    let originalFolder=directory.appendingPathComponent(originalID)
    let heldFolder=directory.appendingPathComponent(originalID+".held")
    try FileManager.default.moveItem(at:originalFolder,to:heldFolder)
    ding.receive(["type":"stopped","session":original,"reason":"user_finish","transcription_complete":true],workerID:oldWorker)
    ding.workerExitReceived=true;ding.workerEOFReceived=true;ding.completeWorkerIfDrained()
    try await wait{ding.callLaunch?.saveBlocked==true || ding.callLaunch==nil}
    try check(ding.currentCacheID==originalID && starts==1 && ding.callLaunch?.incoming?.stopping==false &&
              ding.newButton?.isEnabled==true && ding.newButton?.title=="重试保存",
              "old_save_failure_never_kills_or_restarts_new_capture")
    try FileManager.default.moveItem(at:heldFolder,to:originalFolder)
    ding.beginNewMeeting()
    try await wait{ding.callLaunch?.session != nil || ding.callLaunch==nil}
    try check(ding.phase.phase == .recording && ding.currentCacheID==secondID && ding.activeSession != original &&
              ding.callLaunch?.owns(worker:ding.workerGeneration,session:ding.activeSession)==true && starts==1,
              "save_retry_adopts_original_second_worker")
    ding.receive(["type":"stopped","session":original,"reason":"user_finish"],workerID:oldWorker)
    try check(ding.phase.phase == .recording && ding.currentCacheID==secondID,"old_worker_cannot_finish_new_call")
    ding.performCallAction(dingRequest.followup(.stop))
    try check(ding.phase.phase == .stopped && starts==1 && ding.callLaunch==nil,"ding_matching_stop_after_handoff")
    let abort=CallPromptRequest(action:.start,kind:.dingtalk)
    ding.performCallAction(abort)
    let aborted=ding.callLaunch?.incoming
    ding.performCallAction(abort.followup(.cancel))
    try await wait{aborted?.credentialJob.busy != true}
    try check(aborted != nil && ding.callLaunch==nil && ding.currentCacheID==secondID && starts==1,
              "cancel_during_new_credential_lookup_preserves_previous_session")

    // A late credential response, an ended call and an expired start must all
    // leave the app idle. Exercise the same callback used by the signed app.
    let delayed=owner()
    var launchedLate=false,stillTalking=true
    delayed.callPromptActivityFixture={stillTalking ? [signal]:[]}
    delayed.setRecordingMode(localOnly:false)
    delayed.startupCredentialFixture=cloud.startupCredentialFixture
    delayed.startupWorkerFixture={_ in launchedLate=true}
    delayed.performCallAction(CallPromptRequest(action:.start,kind:.wechat,requestedAt:Date().addingTimeInterval(-25.324)))
    try check(delayed.callLaunch==nil && !delayed.credentialReadJob.waiting && !launchedLate,"expired_call_not_started")
    let fresh=CallPromptRequest(action:.start,kind:.wechat)
    delayed.performCallAction(fresh)
    try check(delayed.credentialReadJob.waiting,"call_uses_configured_recording_mode")
    stillTalking=false
    try await wait{!delayed.credentialReadJob.busy}
    try check(!launchedLate && delayed.callLaunch==nil && !delayed.recordingBusy,"hangup_cancels_delayed_call_before_worker")
    stillTalking=true
    let cancelled=CallPromptRequest(action:.start,kind:.wechat)
    delayed.performCallAction(cancelled)
    delayed.performCallAction(cancelled.followup(.cancel))
    try await wait{!delayed.credentialReadJob.busy}
    try check(!launchedLate && delayed.callLaunch==nil && !delayed.recordingBusy,"cancelled_click_cannot_restart_after_credentials")

    let offline=owner();offline.startWorker(nil,overrideRequest:["local_only":true]);try check(offline.child==nil && offline.phase.phase == .failed,"offline_fixture_cannot_start_production_worker")
    checks += try await recordingDashboardChecks(directory:directory.appendingPathComponent("dashboard",isDirectory:true))
    for v in views {v.timer?.invalidate();v.window.orderOut(nil)}
    return ["type":"startup_flow_checks","passed":checks.count,"checks":checks,"actual_AppKit_primary_buttons":true,"synthetic_saved_pcm":true,"capture":false,"cloud":false,"keychain":false,"offscreen":true,"actual_macOS_permission_dialog_or_paid_provider_verified":false]
}
