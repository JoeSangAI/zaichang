import Foundation

// Synthetic and frozen-feature replay checks. Frozen inputs contain only saved
// embeddings and labels; this helper never opens recordings or meeting audio.
func voiceprintAutomaticLearningChecks()throws->[String] {
    let domain="synthetic_model_output",time="2026-10-08T12:00:00Z"
    var checks:[String]=[]
    func check(_ value:Bool,_ name:String)throws {guard value else{throw Failure(code:name)};checks.append(name)}
    func vector(_ degrees:Double)->[Double] {
        let angle=degrees * .pi / 180
        var v=[Double](repeating:0,count:192);v[0]=cos(angle);v[1]=sin(angle);return v
    }
    func person(_ id:String,_ name:String,_ degrees:Double,_ session:String="baseline",_ enabled:Bool=true)->VoiceprintPerson {
        let samples=(0..<12).map{i in VoiceprintSample(session:session,source:"mic",epoch:"epoch",start:Double(i*5),end:Double(i*5+2),vector:vector(degrees))}
        return VoiceprintPerson(id:id,name:name,authorizedAt:time,enabled:enabled,samples:samples)
    }
    func sample(_ degrees:Double,_ session:String,_ index:Int,_ epoch:String="epoch")->VoiceprintSample {
        VoiceprintSample(session:session,source:"mic",epoch:epoch,start:Double(index*5),end:Double(index*5+2),vector:vector(degrees))
    }
    func base(_ people:[VoiceprintPerson])->VoiceprintArchive {
        let ledger=VoiceprintLearningLedger(baseline:people,contributions:[],revokedConfirmationIDs:[],enabledOverrides:[:])
        return VoiceprintArchive(schema:2,partition:SpeakerEmbeddingBackend.partition,inputKind:domain,revision:1,people:people,learning:ledger)
    }
    func contribution(_ id:String,_ personID:String,_ name:String,_ sample:VoiceprintSample)->VoiceprintLearningContribution {
        VoiceprintLearningContribution(confirmationID:id,personID:personID,name:name,confirmedAt:time,samples:[sample])
    }
    func candidate(_ id:String,_ personID:String,_ key:SessionSpeakerKey,_ degrees:Double,_ anchors:[String],_ revision:Int)->VoiceprintAutomaticCandidate {
        let support=(0..<3).map { i -> VoiceprintAutomaticSupport in
            let evidence=VoiceprintEvidenceRef(id:"\(id)-\(i)",revision:0)
            return VoiceprintAutomaticSupport(evidence:evidence,sample:sample(degrees,key.session,i,key.epoch))
        }
        return VoiceprintAutomaticCandidate(personID:personID,key:key,support:support,anchorConfirmationIDs:anchors,sourceArchiveRevision:revision)
    }
    func key(_ session:String,_ epoch:String="auto-epoch")->SessionSpeakerKey {
        SessionSpeakerKey(session:session,source:"mic",epoch:epoch,identity:"slot:0")
    }

    // Human-only query at cosine .59 stays unknown; coherent .62 support moves
    // it over the existing threshold without changing the projected people.
    let aid=UUID().uuidString
    let baseline=person(aid,"合成人物",0)
    let manualID=UUID().uuidString
    let labeled=try archiveAddingVoiceConfirmation(base([baseline]),contribution:contribution(manualID,aid,"合成人物",sample(53.84,"human-query",0)),domain:domain)
    let originalPeople=labeled.people
    let source=key("automatic-positive")
    let proposed=try proposeAutomaticVoiceprintContribution(labeled,candidate:candidate("positive",aid,source,51.68,[manualID],labeled.revision),domain:domain)
    try check(proposed.accepted && proposed.after.correct>proposed.before.correct && proposed.after.wrong<=proposed.before.wrong,"coherent_human_anchored_candidate_adds_cross_meeting_correct_match")
    try check(proposed.archive.people==originalPeople,"automatic_layer_does_not_change_human_projection")
    try check(activeAutomaticVoiceSamples(archive:proposed.archive,personID:aid).count==3,"automatic_support_is_available_only_as_bounded_supplement")
    let autoRecord=proposed.archive.learning!.contributions.first{$0.automatic != nil}!
    let retry=VoiceprintAutomaticCandidate(personID:aid,key:source,support:candidate("positive",aid,source,51.68,[manualID],proposed.archive.revision).support,anchorConfirmationIDs:[manualID],sourceArchiveRevision:proposed.archive.revision)
    let duplicate=try proposeAutomaticVoiceprintContribution(proposed.archive,candidate:retry,domain:domain)
    try check(!duplicate.accepted && duplicate.reason=="duplicate" && duplicate.archive.revision==proposed.archive.revision,"same_source_retry_is_idempotent")
    let withoutAnchor=try archiveRevokingVoiceConfirmation(proposed.archive,confirmationID:manualID,domain:domain)
    try check(activeAutomaticVoiceSamples(archive:withoutAnchor,personID:aid).isEmpty,"revoking_human_anchor_immediately_hides_automatic_support")
    let afterAutoRevoke=try archiveRevokingVoiceConfirmation(proposed.archive,confirmationID:autoRecord.confirmationID,domain:domain)
    let revokedCandidate=VoiceprintAutomaticCandidate(personID:aid,key:source,support:retry.support,anchorConfirmationIDs:[manualID],sourceArchiveRevision:afterAutoRevoke.revision)
    let cannotResurrect=try proposeAutomaticVoiceprintContribution(afterAutoRevoke,candidate:revokedCandidate,domain:domain)
    try check(!cannotResurrect.accepted && ["revoked","revoked_source"].contains(cannotResurrect.reason ?? ""),"revoked_automatic_source_cannot_resurrect")
    let another=key("automatic-no-self-anchor")
    let automaticOnly=try proposeAutomaticVoiceprintContribution(proposed.archive,candidate:candidate("automatic-only",aid,another,100,[manualID],proposed.archive.revision),domain:domain)
    try check(!automaticOnly.accepted && automaticOnly.reason=="human_match_gate","automatic_samples_never_qualify_future_candidates")
    let unknown=try proposeAutomaticVoiceprintContribution(labeled,candidate:candidate("unknown-person",UUID().uuidString,source,51.68,[manualID],labeled.revision),domain:domain)
    try check(!unknown.accepted && unknown.reason=="unknown_or_disabled_person","automatic_learning_cannot_create_a_person")
    let cancelled=try proposeAutomaticVoiceprintContribution(labeled,candidate:candidate("cancelled",aid,source,51.68,[manualID],labeled.revision),domain:domain,isCurrent:{false})
    try check(!cancelled.accepted && cancelled.reason=="cancelled","cancellation_stops_candidate_replay")

    // Previously unknown B-labeled audio becomes a wrong A name: reject it.
    let bid=UUID().uuidString
    let a=person(UUID().uuidString,"A",0),b=person(bid,"B",90)
    let unknownBID=UUID().uuidString
    let wrongArchive=try archiveAddingVoiceConfirmation(base([a,b]),contribution:contribution(unknownBID,bid,"B",sample(45,"unknown-b",0)),domain:domain)
    let wrongCandidate=try proposeAutomaticVoiceprintContribution(wrongArchive,candidate:candidate("wrong",a.id,key("wrong-source"),36.87,[],wrongArchive.revision),domain:domain)
    try check(!wrongCandidate.accepted && wrongCandidate.reason=="replay_gate" && wrongCandidate.after.newlyWrong>0,"candidate_that_adds_a_wrong_name_is_rejected")

    // The same candidate also turns one previously correct B label into A.
    let correctAID=UUID().uuidString,correctBID=UUID().uuidString
    var lossArchive=try archiveAddingVoiceConfirmation(base([a,b]),contribution:contribution(correctAID,a.id,"A",sample(45,"uncertain-a",0)),domain:domain)
    lossArchive=try archiveAddingVoiceConfirmation(lossArchive,contribution:contribution(correctBID,bid,"B",sample(52,"correct-b",0)),domain:domain)
    let lossCandidate=try proposeAutomaticVoiceprintContribution(lossArchive,candidate:candidate("loss",a.id,key("loss-source"),36.87,[correctAID],lossArchive.revision),domain:domain)
    try check(!lossCandidate.accepted && lossCandidate.reason=="replay_gate" && lossCandidate.after.lostPreviouslyCorrect>0,"candidate_that_loses_a_prior_correct_name_is_rejected")

    // Disabled profiles continue to compete as negatives, while a disabled
    // target cannot receive automatic support.
    let disabled=person(UUID().uuidString,"Disabled",90,"baseline",false)
    let disabledArchive=base([a,disabled])
    try check(disabledArchive.scores(vector(90),excludingSession:"query").first?.0==disabled.id,"disabled_person_remains_a_negative_competitor")
    let disabledCandidate=try proposeAutomaticVoiceprintContribution(disabledArchive,candidate:candidate("disabled",disabled.id,key("disabled-source"),90,[],disabledArchive.revision),domain:domain)
    try check(!disabledCandidate.accepted && disabledCandidate.reason=="unknown_or_disabled_person","disabled_person_cannot_gain_automatic_support")
    checks+=try voiceprintAutomaticLearningScaleChecks()
    return checks
}

private struct FrozenAutomaticFeatureFile:Decodable {
    struct Evidence:Decodable {let id:String;let revision:Int;let key:SessionSpeakerKey;let sample:VoiceprintSample}
    let session:String
    let evidence:[Evidence]
}
private struct FrozenAutomaticCandidateFile:Decodable {
    struct Row:Decodable {let session:String;let name:String;let support_count:Int;let support_ids:[String];let dependency_confirmation_ids:[String];let before:Counts;let after:Counts;let lost_previously_correct:Int;let new_wrong_rows:Int;let passes_strict_gate:Bool
        struct Counts:Decodable {let correct:Int;let unknown:Int;let wrong:Int}
    }
    let candidate_results:[Row]
}

func voiceprintAutomaticFrozenFeatureReplay(archiveURL:URL,featureDirectory:URL,candidateResultsURL:URL)throws->[String] {
    let decodedArchive=try JSONDecoder().decode(VoiceprintArchive.self,from:Data(contentsOf:archiveURL))
    let archive=try decodedArchive.validated(domain:decodedArchive.inputKind)
    let decisions=try JSONDecoder().decode(FrozenAutomaticCandidateFile.self,from:Data(contentsOf:candidateResultsURL))
    let selected=decisions.candidate_results.filter{$0.name=="张三" || $0.new_wrong_rows>0}.prefix(3)
    let files=try FileManager.default.contentsOfDirectory(at:featureDirectory,includingPropertiesForKeys:nil).filter{$0.lastPathComponent.hasSuffix("-features.json")}
    var evidence:[String:FrozenAutomaticFeatureFile.Evidence]=[:]
    for file in files {
        let doc=try JSONDecoder().decode(FrozenAutomaticFeatureFile.self,from:Data(contentsOf:file))
        for row in doc.evidence {evidence[row.id]=row}
    }
    var checks:[String]=[]
    for row in selected {
        let refs=try row.support_ids.map{id -> VoiceprintAutomaticSupport in
            guard let match=evidence[id],match.key.session==row.session else{throw Failure(code:"automatic_frozen_support_missing")}
            return VoiceprintAutomaticSupport(evidence:VoiceprintEvidenceRef(id:match.id,revision:match.revision),sample:match.sample)
        }
        guard let first=refs.first else{throw Failure(code:"automatic_frozen_empty_support")}
        guard let target=archive.people.first(where:{$0.name==row.name}) else{throw Failure(code:"automatic_frozen_target_missing")}
        let candidate=VoiceprintAutomaticCandidate(personID:target.id,key:first.sample.session==row.session ? evidence[first.evidence.id]!.key:SessionSpeakerKey(session:row.session,source:first.sample.source,epoch:first.sample.epoch,identity:"slot:0"),support:refs,anchorConfirmationIDs:row.dependency_confirmation_ids,sourceArchiveRevision:archive.revision)
        let result=try proposeAutomaticVoiceprintContribution(archive,candidate:candidate,domain:archive.inputKind)
        let outcome=result.accepted ? "accepted" : "rejected_\(result.reason ?? "unknown")"
        let gate=result.after.correct>result.before.correct && result.after.wrong<=result.before.wrong && result.after.lostPreviouslyCorrect==0 && result.after.newlyWrong==0
        if row.name=="张三" {
            guard result.accepted,result.after.correct-result.before.correct==3,gate else{throw Failure(code:"automatic_frozen_huang_positive_gate_mismatch")}
        }
        checks.append("native_frozen_\(row.name)_\(row.session)_\(outcome)_expected_pass_\(row.passes_strict_gate)_actual_pass_\(gate)_before_\(result.before.correct)-\(result.before.unknown)-\(result.before.wrong)_after_\(result.after.correct)-\(result.after.unknown)-\(result.after.wrong)_lost_\(result.after.lostPreviouslyCorrect)_newWrong_\(result.after.newlyWrong)")
    }
    return checks
}

// Group-centroid identity: synthetic geometry where every span alone stays
// below the per-span gate, but the group's mean voice is clearly one person.
func voiceprintGroupCentroidChecks()throws->[String] {
    try checkLiveSpeakerInputs()
    let domain="synthetic_model_output",time="2026-10-15T12:00:00Z"
    var checks:[String]=[]
    func check(_ value:Bool,_ name:String)throws {guard value else{throw Failure(code:name)};checks.append(name)}
    func unit(_ parts:[(Int,Double)])->[Double] {
        var v=[Double](repeating:0,count:192);for (i,x) in parts {v[i]+=x}
        let n=sqrt(v.reduce(0){$0+$1*$1});return v.map{$0/n}
    }
    func refs(_ sessions:[String],_ v:[Double])->[VoiceprintSample] {
        sessions.flatMap{s in (0..<3).map{i in VoiceprintSample(session:s,source:"mic",epoch:"e-"+s,start:Double(i*5),end:Double(i*5+2),vector:v)}}
    }
    func person(_ name:String,_ sessions:[String],_ v:[Double],enabled:Bool=true)->VoiceprintPerson {
        VoiceprintPerson(id:UUID().uuidString,name:name,authorizedAt:time,enabled:enabled,samples:refs(sessions,v))
    }
    func archive(_ people:[VoiceprintPerson])->VoiceprintArchive {
        VoiceprintArchive(schema:1,partition:SpeakerEmbeddingBackend.partition,inputKind:domain,revision:1,people:people)
    }
    let key=SessionSpeakerKey(session:"group-query",source:"mic",epoch:"q",identity:"slot:0")
    // Each span: cos 0.55 to A plus its own orthogonal noise.
    let c=0.55,s=sqrt(1-c*c)
    func rows(_ count:Int,extra:[[Double]]=[])->[SavedVoiceRecognitionEvidence] {
        let base=(0..<count).map{i in unit([(0,c),(20+i,s)])}
        return (base+extra).enumerated().map{i,v in
            SavedVoiceRecognitionEvidence(id:"g-\(i)",revision:1,key:key,sample:VoiceprintSample(session:key.session,source:"mic",epoch:"q",start:Double(i*5),end:Double(i*5+2),vector:v))}
    }
    func matcher(_ a:VoiceprintArchive,_ r:[SavedVoiceRecognitionEvidence])->VoiceprintMatcher {
        var m=VoiceprintMatcher(archive:a);m.reset(session:key.session);m.importSavedEvidence(r);return m
    }
    let a=person("组甲",["m1","m2"],unit([(0,1)])),b=person("组乙",["m1","m3"],unit([(1,1)]))
    let two=matcher(archive([a,b]),rows(4))
    let named=two.suggestion(key)
    try check(named?.personID==a.id && named?.groupConsistent==true && named?.evidenceCount==4,"group_centroid_names_group_whose_spans_each_miss_the_strict_gate")
    try check(two.suggestion(key,groupCentroid:false)==nil && two.recommendation(key)==nil,"strict_learning_path_ignores_group_centroid_names")
    try check(matcher(archive([a,b]),rows(2)).suggestion(key)==nil,"group_centroid_needs_three_spans")
    let single=person("单场甲",["m1"],unit([(0,1)]))
    try check(matcher(archive([single,b]),rows(4)).suggestion(key)==nil,"single_meeting_reference_cannot_name_by_group_centroid")
    // Reuse the single-meeting case. A handoff may only produce a question
    // about the responding voice. It never changes the identity verdict.
    do {
        var live=matcher(archive([single,b]),Array(rows(4).dropFirst()))
        live.addresses=["组长":single.name]
        var call:[String:Any]=["session":key.session,"segment_id":"handoff","revision":1,
            "source_id":key.source,"epoch":key.epoch,"start":0.0,"end":1.0,"final":true,"end_time_known":true,
            "speaker":["basis":"anonymous_cluster","cluster_id":1,"source_id":key.source,"epoch":key.epoch],
            "text":"组长，哎，你先来吧。"]
        _=live.observeParent(call,domain:domain)
        let question=live.rollCallQuestion(key)
        try check(question?.personID==single.id && question?.groupConsistent==false &&
                  question?.recognizedSupport==nil && live.suggestion(key)==nil,"invited_voice_is_a_question_only")
        let host=SessionSpeakerKey(session:key.session,source:key.source,epoch:key.epoch,identity:"slot:1")
        try check(live.rollCallQuestion(host)==nil,"invitation_does_not_name_host")
        call["text"]="组乙，你先来吧。"
        _=live.observeParent(call,domain:domain)
        try check(live.rollCallQuestion(key)==nil,"invitation_cannot_override_voice")
        call["text"]="组长，你呢？不，先叫别人。"
        _=live.observeParent(call,domain:domain)
        try check(live.rollCallQuestion(key)==nil && MeetingRollCall.address("我改天带你去见一下组长。")==nil,
                  "withdrawn_invitation_and_mention_do_not_suggest")
    }
    let sameSession=person("同场甲",["m1",key.session],unit([(0,1)]))
    try check(matcher(archive([sameSession,b]),rows(4)).suggestion(key)==nil,"query_meeting_references_do_not_count_as_a_second_meeting")
    let close=person("近似乙",["m1","m3"],unit([(0,0.95),(2,0.31)]))
    try check(matcher(archive([a,close]),rows(4)).suggestion(key)==nil,"close_second_person_withholds_group_name")
    let disabled=person("禁用甲",["m1","m2"],unit([(0,1)]),enabled:false)
    try check(matcher(archive([disabled,b]),rows(4)).suggestion(key)==nil,"disabled_best_person_is_not_named_and_does_not_promote_another")
    // One odd span does not take the name from the whole voice.
    let outlier=matcher(archive([a,b]),rows(4,extra:[unit([(5,1)])])).suggestion(key)
    try check(outlier?.personID==a.id && outlier?.groupConsistent==true && outlier?.support.map(\.id).sorted()==["g-0","g-1","g-2","g-3"],"one_odd_span_does_not_unname_the_voice")
    // Two odd spans that sound alike may be a second person: only the rest are named.
    let second=matcher(archive([a,b]),rows(6,extra:[unit([(5,1)]),unit([(5,1),(6,0.2)])])).suggestion(key)
    try check(second?.personID==a.id && second?.groupConsistent==false && second?.recognizedSupport?.count==6,"a_possible_second_speaker_keeps_per_line_names")
    // Keeping a shown name: weaker evidence for the same person holds it, a
    // closer other person or a person gone from the library does not.
    func verdict(_ people:[VoiceprintPerson],_ evidence:[SavedVoiceRecognitionEvidence],_ shown:VoiceprintPerson)->VoiceprintVerdict {
        matcher(archive(people),evidence).verdict(key,manualNames:[:],shown:SessionAutoName(key:key,personID:shown.id,name:shown.name,archiveRevision:1,support:[]))
    }
    let weak=(0..<4).map{i in unit([(0,0.40),(40,0.40),(20+i,0.82)])}
    let faint=weak.enumerated().map{i,v in SavedVoiceRecognitionEvidence(id:"w-\(i)",revision:1,key:key,sample:VoiceprintSample(session:key.session,source:"mic",epoch:"q",start:Double(i*5),end:Double(i*5+2),vector:v))}
    try check(matcher(archive([a,b]),faint).suggestion(key)?.groupConsistent != true && verdict([a,b],faint,a).candidate?.personID==a.id,"weaker_evidence_keeps_a_shown_name")
    let nearer=person("更像丙",["m1","m3"],unit([(0,0.6),(40,0.8)]))
    try check(verdict([a,nearer],faint,a).candidate?.personID != a.id && !verdict([a,nearer],faint,a).undecided,"someone_closer_ends_a_shown_name")
    try check(verdict([b],faint,a).candidate==nil && !verdict([b],faint,a).undecided,"a_person_gone_from_the_library_loses_the_name")
    try check(verdict([a,b],Array(faint.prefix(2)),a).undecided,"two_spans_cannot_overturn_a_name")
    // A clear voice of another person still withholds the group.
    let conflict=matcher(archive([a,b]),rows(4,extra:[unit([(1,1)])])).suggestion(key)
    try check(conflict==nil,"clear_other_person_span_withholds_group_centroid_name")
    // Schema 2: a revoked confirmation stops counting as a second meeting, and
    // automatic support never does.
    let pid=UUID().uuidString
    let base=VoiceprintPerson(id:pid,name:"账本甲",authorizedAt:time,enabled:true,samples:refs(["m1"],unit([(0,1)])))
    let other=person("账本乙",["m1","m3"],unit([(1,1)]))
    let ledger=VoiceprintLearningLedger(baseline:[base,other],contributions:[],revokedConfirmationIDs:[],enabledOverrides:[:])
    let schema2=VoiceprintArchive(schema:2,partition:SpeakerEmbeddingBackend.partition,inputKind:domain,revision:1,people:[base,other],learning:ledger)
    let confirmation=UUID().uuidString
    let added=try archiveAddingVoiceConfirmation(schema2,contribution:VoiceprintLearningContribution(confirmationID:confirmation,personID:pid,name:"账本甲",confirmedAt:time,samples:refs(["m2"],unit([(0,1)]))),domain:domain)
    try check(matcher(added,rows(4)).suggestion(key)?.personID==pid,"manual_confirmation_from_second_meeting_enables_group_centroid")
    let revoked=try archiveRevokingVoiceConfirmation(added,confirmationID:confirmation,domain:domain)
    try check(matcher(revoked,rows(4)).suggestion(key)==nil,"revoked_confirmation_no_longer_counts_as_second_meeting")
    let table=VoiceprintCentroidTable(archive:added)
    try check(table.scores(unit([(0,1)]),excludingSession:"none").first?.sessions==2,"centroid_table_counts_reference_meetings")
    return checks
}

// Frozen real-feature replay (saved embeddings only; never opens audio). Groups:
// human ledger labels (session, source, epoch, person) plus exported saved
// group evidence. Prints each row's decision under the strict and new rules.
func voiceprintGroupFrozenReplay(archiveURL:URL,featureDirectory:URL)throws->[String:Any] {
    let archive=try JSONDecoder().decode(VoiceprintArchive.self,from:Data(contentsOf:archiveURL))
    var groups:[String:[SavedVoiceRecognitionEvidence]]=[:]
    if let ledger=archive.learning {
        var labels:[(String,VoiceprintSample)]=[]
        for p in ledger.baseline {for s in p.samples where !labels.contains(where:{voiceSampleOverlap($0.1,s)}) {labels.append((p.id,s))}}
        for c in ledger.contributions where c.automatic==nil && !ledger.revokedConfirmationIDs.contains(c.confirmationID) {
            for s in c.samples where !labels.contains(where:{$0.0==c.personID && voiceSampleOverlap($0.1,s)}) {labels.append((c.personID,s))}
        }
        for (pid,s) in labels where Set(labels.filter{voiceSampleOverlap($0.1,s)}.map(\.0)).count==1 {
            let key=SessionSpeakerKey(session:s.session,source:s.source,epoch:s.epoch,identity:"person:"+pid)
            groups["A",default:[]].append(SavedVoiceRecognitionEvidence(id:"\(s.session)|\(s.source)|\(s.start)|\(s.end)",revision:0,key:key,sample:s))
        }
    }
    let files=try FileManager.default.contentsOfDirectory(at:featureDirectory,includingPropertiesForKeys:nil).filter{$0.lastPathComponent.hasSuffix("-features.json")}
    for file in files.sorted(by:{$0.path<$1.path}) {
        let doc=try JSONDecoder().decode(FrozenAutomaticFeatureFile.self,from:Data(contentsOf:file))
        for e in doc.evidence {groups["B",default:[]].append(SavedVoiceRecognitionEvidence(id:"\(e.sample.session)|\(e.sample.source)|\(e.sample.start)|\(e.sample.end)",revision:e.revision,key:e.key,sample:e.sample))}
    }
    var out:[String:Any]=["revision":archive.revision,"capture":false,"cloud":false,"original_files_modified":false]
    for (name,rows) in groups {
        var strict:[String:String]=[:],group:[String:String]=[:]
        for session in Set(rows.map(\.key.session)).sorted() {
            var m=VoiceprintMatcher(archive:archive);m.reset(session:session)
            let mine=rows.filter{$0.key.session==session}
            for key in Set(mine.map(\.key)) {m.importSavedEvidence(mine.filter{$0.key==key})}
            for key in Set(mine.map(\.key)) {
                let ids=mine.filter{$0.key==key}.map(\.id)
                for (rule,flag) in [("strict",false),("group",true)] {
                    guard let r=m.suggestion(key,groupCentroid:flag) else{continue}
                    let named=r.groupConsistent ? ids:(r.recognizedSupport ?? []).map(\.id)
                    for id in named {if rule=="strict" {strict[id]=r.personID}else{group[id]=r.personID}}
                }
            }
        }
        out[name]=["rows":rows.count,"strict":strict,"group":group]
    }
    // Leave each real meeting out. Measure just the acoustic gate on a
    // contiguous first reply, without manufacturing any textual invitations.
    if let rows=groups["A"] {
        let table=VoiceprintCentroidTable(archive:archive)
        var tested=0,correct=0,wrong=0
        for (key,lines) in Dictionary(grouping:rows,by:\.key) {
            let reply=lines.map(\.sample).sorted{$0.start<$1.start}.prefix(3)
            guard reply.count==3,reply.last!.end-reply.first!.start<=75 else{continue}
            tested+=1
            if let winner=table.replyWinner(reply.map(\.vector),excludingSession:key.session) {
                if "person:"+winner==key.identity {correct+=1}else{wrong+=1}
            }
        }
        out["handoff_acoustics"]=["tested":tested,"correct":correct,"wrong":wrong]
    }
    out["live"]=voiceprintVerdictReplay(archive:archive,rows:groups["B"] ?? [])
    return out
}
// Each saved voice, line by line as a meeting would bring it, through the one
// verdict. The second pass takes the recognised person out of the library:
// whoever is named then is a stranger wearing a name.
private func voiceprintVerdictReplay(archive:VoiceprintArchive,rows:[SavedVoiceRecognitionEvidence])->[String:Any] {
    struct Run {var ever=Set<String>();var end:String?;var lost=0;var switched=0;var after:String?}
    func run(_ matcher:VoiceprintMatcher,_ key:SessionSpeakerKey,_ lines:[SavedVoiceRecognitionEvidence])->Run {
        var result=Run(),window:[SavedVoiceRecognitionEvidence]=[],shown:SessionAutoName?
        func judge(_ lines:[SavedVoiceRecognitionEvidence])->VoiceprintVerdict {
            var m=matcher;m.reset(session:key.session);m.importSavedEvidence(lines);return m.verdict(key,manualNames:[:],shown:shown)
        }
        for line in lines {
            if window.contains(where:{$0.sample.start<line.sample.end && $0.sample.end>line.sample.start}) {continue}
            window=Array((window+[line]).suffix(8))
            let verdict=judge(window);if verdict.undecided {continue}
            let now=verdict.conflict ? nil:verdict.candidate.flatMap{$0.groupConsistent ? $0:nil}
            if let before=shown {if now==nil {result.lost+=1}else if now?.personID != before.personID {result.switched+=1}}
            shown=now.map{SessionAutoName(key:key,personID:$0.personID,name:$0.name,archiveRevision:$0.archiveRevision,support:[])}
            if let now {result.ever.insert(now.personID)}
        }
        result.end=shown?.personID
        let picked=lines.count<=24 ? lines:(0..<24).map{lines[Int((Double($0*(lines.count-1))/23).rounded())]}
        let last=judge(picked)
        result.after=last.conflict ? nil:last.undecided ? result.end:last.candidate.flatMap{$0.groupConsistent ? $0.personID:nil}
        return result
    }
    var voices:[[String:Any]]=[],strangers:[[String:Any]]=[]
    let full=VoiceprintMatcher(archive:archive),byKey=Dictionary(grouping:rows,by:\.key)
    for (key,unsorted) in byKey.sorted(by:{($0.key.session,$0.key.source,$0.key.epoch,$0.key.identity)<($1.key.session,$1.key.source,$1.key.epoch,$1.key.identity)}) where unsorted.count>=3 {
        let lines=unsorted.sorted{$0.sample.end<$1.sample.end},result=run(full,key,lines)
        voices.append(["ever":result.ever.count,"end":result.end != nil,"after":result.after != nil,"lost":result.lost,"switched":result.switched])
        let who=result.ever.union([result.after].compactMap{$0});guard !who.isEmpty else{continue}
        var without=archive;without.people.removeAll{who.contains($0.id)}
        if let ledger=archive.learning {
            without.learning=VoiceprintLearningLedger(baseline:ledger.baseline.filter{!who.contains($0.id)},contributions:ledger.contributions.filter{!who.contains($0.personID)},
                revokedConfirmationIDs:ledger.revokedConfirmationIDs,enabledOverrides:ledger.enabledOverrides.filter{!who.contains($0.key)})
        }
        let stranger=run(VoiceprintMatcher(archive:without),key,lines)
        strangers.append(["ever":stranger.ever.count,"end":stranger.end != nil,"after":stranger.after != nil])
    }
    func total(_ list:[[String:Any]],_ field:String)->Int {list.reduce(0){$0+(($1[field] as? Bool).map{$0 ? 1:0} ?? ($1[field] as? Int) ?? 0)}}
    return ["voices":voices.count,"named_live":voices.filter{($0["ever"] as! Int)>0}.count,"named_at_end":total(voices,"end"),"named_after":total(voices,"after"),
        "names_lost":total(voices,"lost"),"voices_losing_a_name":voices.filter{($0["lost"] as! Int)>0}.count,"switched":total(voices,"switched"),
        "stranger_trials":strangers.count,"stranger_named_live":strangers.filter{($0["ever"] as! Int)>0}.count,"stranger_named_at_end":total(strangers,"end"),"stranger_named_after":total(strangers,"after")]
}

// MARK: synthetic archive of realistic shape (generated vectors only)

private struct SyntheticVoiceRandom {
    var state:UInt64
    mutating func next()->UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z=state
        z=(z ^ (z>>30)) &* 0xBF58476D1CE4E5B9
        z=(z ^ (z>>27)) &* 0x94D049BB133111EB
        return z ^ (z>>31)
    }
    mutating func below(_ bound:Int)->Int {Int(next() % UInt64(bound))}
    mutating func unit()->Double {Double(next()>>11)/Double(1<<53)}
    mutating func uuid()->String {
        var bytes=(0..<16).map{_ in UInt8(truncatingIfNeeded:next())}
        bytes[6]=(bytes[6]&0x0f)|0x40;bytes[8]=(bytes[8]&0x3f)|0x80
        let hex=bytes.map{String(format:"%02X",$0)}.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
    }
}
struct SyntheticVoiceLearningFixture {
    struct Source {let person:String;let key:SessionSpeakerKey;let support:[VoiceprintAutomaticSupport]}
    let domain:String
    let archive:VoiceprintArchive
    let sources:[Source]
    // Confirmations per person, as the reference tables group them.
    let manualCounts:[Int]
}
// People come in six kinds so the replay meets every outcome: a lone voice
// with one far confirmation that a candidate can bring within reach, two
// voices 90 degrees apart with a confirmation halfway, and the same shapes
// with spread-out samples in two recording conditions. Sample counts fall off
// steeply from the first person, like an archive that grew with use.
func syntheticVoiceLearningFixture(percent:Int,candidates:Int)throws->SyntheticVoiceLearningFixture {
    let domain="synthetic_model_output",time="2026-10-08T12:00:00Z"
    var random=SyntheticVoiceRandom(state:0x5EED_0000 &+ UInt64(percent))
    let peopleCount=max(6,min(48,48*percent/100)),sessionCount=max(6,72*percent/100)
    func vector(plane:Int,degrees:Double,spare:Int?)->[Double] {
        let angle=degrees * .pi / 180,side=spare == nil ? 0.0:0.15,main=(1-side*side).squareRoot()
        var v=[Double](repeating:0,count:192)
        v[2*plane]=cos(angle)*main;v[2*plane+1]=sin(angle)*main
        if let spare {v[128+spare]=side}
        return v
    }
    struct Shape {let id:String;let name:String;let plane:Int;let base:Double;let toward:Double;let spread:Bool}
    var shapes:[Shape]=[],plane=0
    for index in 0..<peopleCount {
        let kind=index%6
        if kind==2 || kind==5 {
            shapes.append(Shape(id:random.uuid(),name:"合成人物\(index)",plane:plane-1,base:90,toward:-1,spread:kind==5))
        } else {
            shapes.append(Shape(id:random.uuid(),name:"合成人物\(index)",plane:plane,base:0,toward:1,spread:kind>=3))
            plane+=1
        }
    }
    var slots:[String:Int]=[:]
    func place(_ session:String,_ count:Int,reuse:Bool)->[Int] {
        let used=slots[session] ?? 0
        if reuse,used>=count {return Array(0..<count)}
        slots[session]=used+count
        return Array(used..<(used+count))
    }
    func sample(_ shape:Shape,_ session:String,_ slot:Int,offset:Double,epoch:String="epoch")->VoiceprintSample {
        let spare:Int?=shape.spread ? random.below(64):nil
        return VoiceprintSample(session:session,source:"mic",epoch:epoch,start:Double(slot*5),end:Double(slot*5+2),vector:vector(plane:shape.plane,degrees:shape.base+shape.toward*offset,spare:spare))
    }
    var baseline:[VoiceprintPerson]=[],contributions:[VoiceprintLearningContribution]=[],revoked:[String]=[],manualCounts:[Int]=[]
    for (index,shape) in shapes.enumerated() {
        if index<3 {
            let session="base-\(index)"
            baseline.append(VoiceprintPerson(id:shape.id,name:shape.name,authorizedAt:time,enabled:true,samples:place(session,8,reuse:false).map{sample(shape,session,$0,offset:0)}))
        }
        var remaining=max(index<3 ? 0:6,Int(Double(228*percent/100)/pow(Double(index+1),1.2))),own=0
        while remaining>0 {
            let count=min(remaining,1+random.below(6)),session="meeting-\(random.below(sessionCount))"
            // Some confirmations sit on speech another one already covers.
            let second=shape.spread && random.below(3)==0
            let rows=place(session,count,reuse:random.below(20)==0).map{slot in
                sample(shape,session,slot,offset:shape.spread ? (second ? 36+8*random.unit():-10+20*random.unit()):0)
            }
            let id=random.uuid()
            contributions.append(VoiceprintLearningContribution(confirmationID:id,personID:shape.id,name:shape.name,confirmedAt:time,samples:rows))
            if random.below(12)==0 {revoked.append(id)} else {own+=count}
            remaining-=count
        }
        // One confirmation short of a name: 53.84 degrees from a lone voice,
        // or halfway between two voices.
        let far="far-\(index)",id=random.uuid()
        contributions.append(VoiceprintLearningContribution(confirmationID:id,personID:shape.id,name:shape.name,confirmedAt:time,samples:[sample(shape,far,0,offset:index%3==0 ? 53.84:45)]))
        manualCounts.append(own+1)
    }
    // Automatic evidence already in the ledger: one in use, one whose speech a
    // later confirmation covers.
    for (index,shape) in shapes.enumerated() where index%6==3 {
        guard let anchor=contributions.first(where:{$0.personID==shape.id && !revoked.contains($0.confirmationID)}) else{continue}
        for (session,slots) in [("earlier-\(index)",[0,1,2]),(anchor.session,[0,1,2])] {
            let key=SessionSpeakerKey(session:session,source:"mic",epoch:"earlier-epoch",identity:"slot:\(index%8)")
            let rows=slots.map{sample(shape,session,$0,offset:4,epoch:key.epoch)}
            let refs=slots.map{VoiceprintEvidenceRef(id:"earlier-\(index)-\(session)-\($0)",revision:0)}
            let before=VoiceprintAutomaticReplay(correct:1,wrong:0,unknown:1,lostPreviouslyCorrect:0,newlyWrong:0)
            let after=VoiceprintAutomaticReplay(correct:2,wrong:0,unknown:0,lostPreviouslyCorrect:0,newlyWrong:0)
            let evidence=VoiceprintAutomaticEvidence(key:key,support:refs,anchorConfirmationIDs:[anchor.confirmationID],sourceArchiveRevision:1,replayBefore:before,replayAfter:after)
            contributions.append(VoiceprintLearningContribution(confirmationID:automaticContributionID(personID:shape.id,key:key,support:refs),personID:shape.id,name:shape.name,confirmedAt:time,samples:rows,automatic:evidence))
        }
    }
    var overrides:[String:Bool]=[:]
    if let last=shapes.last {overrides[last.id]=false}
    let ledger=VoiceprintLearningLedger(baseline:baseline,contributions:contributions,revokedConfirmationIDs:revoked,enabledOverrides:overrides)
    let archive=try archiveWithVoiceLedger(nil,ledger:ledger,domain:domain)
    var sources:[SyntheticVoiceLearningFixture.Source]=[]
    for index in 0..<candidates {
        let who=index%peopleCount,shape=shapes[who],round=index/peopleCount
        let offset:Double=who%3==0 ? [51.68,51.68,20][round%3]:[36.87,0,20][round%3]
        let key=SessionSpeakerKey(session:"candidate-\(index)",source:"mic",epoch:"candidate-epoch",identity:"slot:\(index%8)")
        let support=(0..<3).map {i in
            VoiceprintAutomaticSupport(evidence:VoiceprintEvidenceRef(id:"candidate-\(index)-\(i)",revision:0),sample:sample(shape,key.session,i,offset:offset+(shape.spread ? Double(i):0),epoch:key.epoch))
        }
        sources.append(.init(person:shape.id,key:key,support:support))
    }
    return SyntheticVoiceLearningFixture(domain:domain,archive:archive,sources:sources,manualCounts:manualCounts)
}

struct SyntheticVoiceLearningRun {
    var archive:VoiceprintArchive
    var results:[VoiceprintAutomaticLearningResult]=[]
    var starts:[VoiceprintArchive]=[]
    var outcomes:[String]=[]
    var replays=0,comparisons=0
}
// The same loop the app runs after a meeting: each source is proposed against
// the archive the previous one left.
func syntheticVoiceLearningRun(_ fixture:SyntheticVoiceLearningFixture,shared:Bool)throws->SyntheticVoiceLearningRun {
    var run=SyntheticVoiceLearningRun(archive:fixture.archive)
    let cache=VoiceprintAutomaticReplayCache()
    for source in fixture.sources {
        let ledger=run.archive.learning!
        let anchors=ledger.contributions.filter{$0.automatic==nil && $0.personID==source.person && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}.map(\.confirmationID).sorted()
        let candidate=VoiceprintAutomaticCandidate(personID:source.person,key:source.key,support:source.support,anchorConfirmationIDs:anchors,sourceArchiveRevision:run.archive.revision)
        let result=try proposeAutomaticVoiceprintContribution(run.archive,candidate:candidate,domain:fixture.domain,now:Date(timeIntervalSince1970:1_800_000_000),replayCache:shared ? cache:nil)
        run.starts.append(run.archive);run.results.append(result)
        run.outcomes.append("\(result.accepted ? "accepted":result.reason ?? "none") \(result.before.correct)/\(result.before.wrong)/\(result.before.unknown) \(result.after.correct)/\(result.after.wrong)/\(result.after.unknown)/\(result.after.lostPreviouslyCorrect)/\(result.after.newlyWrong)")
        if result.accepted {run.archive=result.archive}
    }
    run.replays=cache.replays;run.comparisons=cache.comparisons
    return run
}

// MARK: reference replay. The plain form of the rules: every table is built on
// its own and every pair is compared each time. The app's faster path must
// give exactly these answers.

private func referenceSimilarity(_ a:VoiceprintSample,_ b:VoiceprintSample)->Double {
    zip(a.vector,b.vector).reduce(0.0){$0+$1.0*$1.1}
}
private func referenceLearnedSamples(_ values:[VoiceprintSample])->[VoiceprintSample] {
    var groups:[[VoiceprintSample]]=[]
    for sample in uniqueVoiceSamples(values) {
        if let index=groups.firstIndex(where:{$0.allSatisfy{referenceSimilarity($0,sample)>=0.60}}) {groups[index].append(sample)}
        else {groups.append([sample])}
    }
    let eligible=groups.filter{$0.count>=3}.flatMap{$0}
    return uniqueVoiceSamples(values).filter{eligible.contains($0)}
}
private func referenceHumanSamples(_ archive:VoiceprintArchive,_ person:VoiceprintPerson,excludingSession:String?)->[VoiceprintSample] {
    guard let ledger=archive.learning else{return person.samples.filter{$0.session != excludingSession}}
    let original=(ledger.baseline.first{$0.id==person.id}?.samples ?? []).filter{$0.session != excludingSession}
    let manual=ledger.contributions.filter {
        $0.personID==person.id && $0.automatic==nil &&
        !ledger.revokedConfirmationIDs.contains($0.confirmationID)
    }.flatMap(\.samples).filter{$0.session != excludingSession}
    return original+uniqueVoiceSamples(referenceLearnedSamples(manual)).filter {sample in
        !original.contains(where:{voiceSampleOverlap($0,sample)})
    }
}
private func referenceAutomaticSamples(_ archive:VoiceprintArchive,personID:String)->[VoiceprintSample] {
    guard let ledger=archive.learning else{return []}
    let allManual=ledger.contributions.filter{$0.automatic==nil && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}.flatMap(\.samples)
    let active=ledger.contributions.reversed().filter { contribution in
        guard contribution.personID==personID,!ledger.revokedConfirmationIDs.contains(contribution.confirmationID),
              let evidence=contribution.automatic else{return false}
        let anchors=Set(ledger.contributions.filter{$0.automatic==nil && $0.personID==personID && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}.map(\.confirmationID))
        guard evidence.anchorConfirmationIDs.allSatisfy(anchors.contains),
              (evidence.anchorConfirmationIDs.isEmpty && ledger.baseline.contains(where:{$0.id==personID}) || !evidence.anchorConfirmationIDs.isEmpty) else{return false}
        return !contribution.samples.contains(where:{auto in allManual.contains(where:{voiceSampleOverlap($0,auto)})})
    }
    var selected:[VoiceprintSample]=[]
    let human=(archive.people.first(where:{$0.id==personID})?.samples ?? [])
    for sample in active.flatMap(\.samples) {
        guard selected.count<voiceprintMaximumAutomaticSamplesPerPerson,
              !human.contains(where:{voiceSampleOverlap($0,sample)}),
              !selected.contains(where:{voiceSampleOverlap($0,sample)}) else{continue}
        selected.append(sample)
    }
    return selected
}
private struct ReferenceVoiceTable {
    let rows:[(id:String,vectors:[[Double]])]
    init(archive:VoiceprintArchive,excludingSession:String?,includingAutomatic:Bool) {
        rows=archive.people.map {p in
            let automatic=includingAutomatic ? Array(referenceAutomaticSamples(archive,personID:p.id).prefix(voiceprintMaximumAutomaticSamplesPerPerson)) : []
            let references=uniqueVoiceSamples(referenceHumanSamples(archive,p,excludingSession:excludingSession) + automatic)
            return (p.id,references.filter{$0.session != excludingSession}.map(\.vector))
        }
    }
    func scores(_ vector:[Double])->[(String,Double)] {
        rows.compactMap {row in
            let scores=row.vectors.map{other in zip(vector,other).reduce(0.0){$0+$1.0*$1.1}}.sorted(by:>)
            guard scores.count>=3 else{return nil}
            return (row.id,(scores[0]+scores[1])/2)
        }.sorted{$0.1>$1.1}
    }
}
private func referenceLabels(_ ledger:VoiceprintLearningLedger)->[(sample:VoiceprintSample,personID:String)] {
    let manual=ledger.contributions.filter{$0.automatic==nil && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}
    var rows:[(VoiceprintSample,String)]=[]
    for person in ledger.baseline {for sample in person.samples {
        if rows.contains(where:{voiceSampleOverlap($0.0,sample)}) {continue}
        rows.append((sample,person.id))
    }}
    for contribution in manual {for sample in contribution.samples {
        if rows.contains(where:{voiceSampleOverlap($0.0,sample) && $0.1==contribution.personID}) {continue}
        rows.append((sample,contribution.personID))
    }}
    return rows
}
private func referenceReplay(_ archive:VoiceprintArchive)->VoiceprintAutomaticReplay {
    let labels=referenceLabels(archive.learning!)
    var tables:[String:ReferenceVoiceTable]=[:]
    var correct=0,wrong=0,unknown=0
    for row in labels {
        let colliding=labels.filter{voiceSampleOverlap($0.sample,row.sample)}
        guard Set(colliding.map(\.personID)).count==1 else{continue}
        let table=tables[row.sample.session] ?? ReferenceVoiceTable(archive:archive,excludingSession:row.sample.session,includingAutomatic:true)
        tables[row.sample.session]=table
        let scores=table.scores(row.sample.vector)
        guard let best=scores.first,best.1>=0.60,
              best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 else{unknown+=1;continue}
        if best.0==row.personID {correct+=1}else{wrong+=1}
    }
    return VoiceprintAutomaticReplay(correct:correct,wrong:wrong,unknown:unknown,lostPreviouslyCorrect:0,newlyWrong:0)
}
private func referenceComparison(_ after:VoiceprintAutomaticReplay,beforeArchive:VoiceprintArchive,afterArchive:VoiceprintArchive)->VoiceprintAutomaticReplay {
    let labels=referenceLabels(beforeArchive.learning!)
    var oldTables:[String:ReferenceVoiceTable]=[:],freshTables:[String:ReferenceVoiceTable]=[:]
    var lost=0,newWrong=0
    for row in labels {
        let colliding=labels.filter{voiceSampleOverlap($0.sample,row.sample)}
        guard Set(colliding.map(\.personID)).count==1 else{continue}
        let session=row.sample.session
        let oldTable=oldTables[session] ?? ReferenceVoiceTable(archive:beforeArchive,excludingSession:session,includingAutomatic:true)
        let freshTable=freshTables[session] ?? ReferenceVoiceTable(archive:afterArchive,excludingSession:session,includingAutomatic:true)
        oldTables[session]=oldTable;freshTables[session]=freshTable
        func classification(_ scores:[(String,Double)])->String? {
            guard let top=scores.first,top.1>=0.60,top.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 else{return nil}
            return top.0
        }
        let oldResult=classification(oldTable.scores(row.sample.vector)),newResult=classification(freshTable.scores(row.sample.vector))
        if oldResult==row.personID && newResult != row.personID {lost+=1}
        if oldResult == nil && newResult != nil && newResult != row.personID {newWrong+=1}
    }
    return VoiceprintAutomaticReplay(correct:after.correct,wrong:after.wrong,unknown:after.unknown,lostPreviouslyCorrect:lost,newlyWrong:newWrong)
}
// The archive a candidate would leave, as far as matching can tell.
private func referenceProbe(_ old:VoiceprintArchive,_ source:SyntheticVoiceLearningFixture.Source)->VoiceprintArchive {
    var ledger=old.learning!
    let support=source.support.sorted{$0.evidence.id<$1.evidence.id}
    let zero=VoiceprintAutomaticReplay(correct:0,wrong:0,unknown:0,lostPreviouslyCorrect:0,newlyWrong:0)
    let anchors=ledger.contributions.filter{$0.automatic==nil && $0.personID==source.person && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}.map(\.confirmationID).sorted()
    let evidence=VoiceprintAutomaticEvidence(key:source.key,support:support.map(\.evidence),anchorConfirmationIDs:anchors,sourceArchiveRevision:old.revision,replayBefore:zero,replayAfter:zero)
    ledger.contributions.append(VoiceprintLearningContribution(confirmationID:automaticContributionID(personID:source.person,key:source.key,support:support.map(\.evidence)),personID:source.person,name:"-",confirmedAt:"-",samples:support.map(\.sample),automatic:evidence))
    return VoiceprintArchive(schema:2,partition:old.partition,inputKind:old.inputKind,revision:old.revision+1,people:old.people,learning:ledger)
}

private func voiceLearningCPUSeconds()->Double {Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))/1e9}

func voiceprintAutomaticLearningScaleChecks()throws->[String] {
    var checks:[String]=[]
    func check(_ value:Bool,_ name:String)throws {guard value else{throw Failure(code:name)};checks.append(name)}
    let small=try syntheticVoiceLearningFixture(percent:12,candidates:12)
    let ledger=small.archive.learning!
    let labels=referenceLabels(ledger)

    // Every table the app builds, for any excluded meeting, scores exactly as
    // the plain construction does.
    let humanOnly=VoiceprintArchive(schema:1,partition:small.archive.partition,inputKind:small.archive.inputKind,revision:small.archive.revision,people:small.archive.people,learning:nil)
    var sessions:[String?]=[nil,"no-such-meeting"]
    for row in labels where !sessions.contains(row.sample.session) {sessions.append(row.sample.session)}
    for contribution in ledger.contributions where !sessions.contains(contribution.session) {sessions.append(contribution.session)}
    let probes=stride(from:0,to:labels.count,by:max(1,labels.count/24)).map{labels[$0].sample.vector}
    func same(_ a:[(String,Double)],_ b:[(String,Double)])->Bool {
        a.count==b.count && zip(a,b).allSatisfy{$0.0==$1.0 && $0.1.bitPattern==$1.1.bitPattern}
    }
    var tablesMatch=true
    for session in sessions {
        for (archive,automatic) in [(small.archive,true),(small.archive,false),(humanOnly,false)] {
            let expected=ReferenceVoiceTable(archive:archive,excludingSession:session,includingAutomatic:automatic)
            let actual=VoiceprintReferenceTable(archive:archive,excludingSession:session,includingAutomatic:automatic)
            for probe in probes where !same(expected.scores(probe),actual.scores(probe)) {tablesMatch=false}
        }
    }
    try check(tablesMatch,"reference_tables_score_exactly_as_the_plain_construction_for_every_excluded_meeting")

    // A whole learning pass decides every source the same way, with the same
    // counts, whether or not the replay work is shared between sources.
    let shared=try syntheticVoiceLearningRun(small,shared:true),alone=try syntheticVoiceLearningRun(small,shared:false)
    var replayMatches=true,plain:[Int:VoiceprintAutomaticReplay]=[:]
    for (index,result) in shared.results.enumerated() {
        let start=shared.starts[index]
        // A rejected source leaves the archive, and so its plain replay, as it was.
        let before=plain[start.revision] ?? referenceReplay(start)
        plain[start.revision]=before
        if result.before != before {replayMatches=false}
        guard result.accepted || result.reason=="replay_gate" else{continue}
        let probe=referenceProbe(start,small.sources[index])
        let after=referenceComparison(referenceReplay(probe),beforeArchive:start,afterArchive:probe)
        if result.after != after {replayMatches=false}
        let passes=after.correct>result.before.correct && after.lostPreviouslyCorrect==0 && after.wrong<=result.before.wrong && after.newlyWrong==0
        if result.accepted != passes {replayMatches=false}
    }
    try check(replayMatches,"learning_pass_counts_and_decisions_equal_the_plain_replay")
    try check(shared.outcomes==alone.outcomes && shared.archive.learning==alone.archive.learning && shared.archive.people==alone.archive.people && shared.archive.revision==alone.archive.revision,"sharing_replay_work_between_sources_changes_no_decision")
    let reasons=Set(shared.results.map{$0.accepted ? "accepted":$0.reason ?? ""})
    try check(reasons.isSuperset(of:["accepted","replay_gate","human_match_gate","unknown_or_disabled_person"]) && shared.results.contains{$0.after.newlyWrong>0},"synthetic_pass_exercises_accepting_and_rejecting_outcomes")

    // Cost: an archive state is replayed once, and each pair of one person's
    // confirmations is compared at most once for it, however many meetings
    // the labels come from.
    func pairs(_ fixture:SyntheticVoiceLearningFixture)->Int {fixture.manualCounts.reduce(0){$0+$1*($1-1)/2}}
    try check(shared.replays<=small.sources.count+1 && shared.comparisons<=shared.replays*pairs(small),"each_archive_state_is_replayed_once_and_each_pair_compared_once")
    // Twice the archive is about four times the label-by-reference comparisons
    // for each state; rebuilding tables per meeting made it far steeper.
    // Measured on this thread's own processor time, so other work on the
    // machine does not count.
    var perState:[Double]=[]
    for percent in [25,50] {
        let fixture=try syntheticVoiceLearningFixture(percent:percent,candidates:12)
        let started=voiceLearningCPUSeconds()
        let run=try syntheticVoiceLearningRun(fixture,shared:true)
        perState.append((voiceLearningCPUSeconds()-started)/Double(max(1,run.replays)))
    }
    try check(perState[1]<=perState[0]*6,"doubling_the_archive_costs_at_most_six_times_per_replayed_state")
    return checks
}

// Developer measurement on a synthetic archive: `percent` 100 is about the
// size of a long-used archive (48 people, some 900 confirmations, 72 meetings).
func voiceprintAutomaticLearningScaleReport(percent:Int,candidates:Int)throws->[String:Any] {
    let fixture=try syntheticVoiceLearningFixture(percent:percent,candidates:candidates)
    let ledger=fixture.archive.learning!
    let wall=Date(),cpu=voiceLearningCPUSeconds()
    let run=try syntheticVoiceLearningRun(fixture,shared:true)
    return ["percent":percent,"people":fixture.archive.people.count,"confirmations":fixture.manualCounts.reduce(0,+),"meetings":Set(ledger.contributions.map(\.session)).count,
            "sources":candidates,"seconds":(Date().timeIntervalSince(wall)*100).rounded()/100,"cpu_seconds":((voiceLearningCPUSeconds()-cpu)*100).rounded()/100,
            "replays":run.replays,"comparisons":run.comparisons,"outcomes":run.outcomes,"capture":false,"cloud":false]
}
