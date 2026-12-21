import Foundation
import Darwin

// Local, bounded voice features only. No audio, network, or credentials. Human
// confirmations anchor profiles; separately marked automatic evidence is only a
// replay-verified supplement and never acts as a human label.
struct VoiceprintPerson:Codable,Equatable {
    let id:String;let name:String;let authorizedAt:String;var enabled:Bool;let samples:[VoiceprintSample]
    let sharedPerson:SharedPersonReference?
    init(id:String,name:String,authorizedAt:String,enabled:Bool,samples:[VoiceprintSample],sharedPerson:SharedPersonReference?=nil) {
        self.id=id;self.name=name;self.authorizedAt=authorizedAt;self.enabled=enabled;self.samples=samples;self.sharedPerson=sharedPerson
    }
}
struct VoiceprintArchive:Codable {
    let schema:Int;let partition:String;let inputKind:String;var revision:Int;var people:[VoiceprintPerson]
    var learning:VoiceprintLearningLedger?=nil
    func validated(domain:String)throws->Self {
        guard [1,2].contains(schema),partition==SpeakerEmbeddingBackend.partition,inputKind==domain,revision>=1,
              people.count<=voiceprintMaximumPeople,Set(people.map(\.id)).count==people.count,people.allSatisfy(validVoicePerson) else{throw ProfileStoreError.invalid}
        if schema==1 {
            guard learning==nil,!people.isEmpty else{throw ProfileStoreError.invalid}
        } else {
            guard let ledger=learning,ledger.baseline.count<=voiceprintMaximumPeople,Set(ledger.baseline.map(\.id)).count==ledger.baseline.count,
                  ledger.baseline.allSatisfy(validVoicePerson),ledger.contributions.count<=voiceprintMaximumContributions,
                  Set(ledger.contributions.map(\.confirmationID)).count==ledger.contributions.count,
                  ledger.contributions.allSatisfy(validVoiceContribution),
                  ledger.contributions.reduce(0,{$0+$1.samples.count})<=voiceprintMaximumContributionSamples,
                  ledger.revokedConfirmationIDs.count<=voiceprintMaximumRevocations,
                  Set(ledger.revokedConfirmationIDs).count==ledger.revokedConfirmationIDs.count,
                  ledger.revokedConfirmationIDs.allSatisfy({UUID(uuidString:$0) != nil}),
                  ledger.enabledOverrides.count<=128,ledger.enabledOverrides.keys.allSatisfy({UUID(uuidString:$0) != nil}),
                  validAutomaticVoiceLedger(ledger),
                  (ledger.personNames ?? [:]).allSatisfy({UUID(uuidString:$0.key) != nil && !$0.value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.value.count<=80 && !$0.value.unicodeScalars.contains(where:{$0.value<32})}),
                  try projectVoiceLedger(ledger)==people else{throw ProfileStoreError.invalid}
        }
        return self
    }
    static func validVector(_ vector:[Double])->Bool {vector.count==192 && vector.allSatisfy(\.isFinite) && abs(vector.reduce(0){$0+$1*$1}-1)<0.001}
    func scores(_ vector:[Double],excludingSession:String?=nil)->[(String,Double)] {
        scores(vector,excludingSession:excludingSession,includingAutomatic:true)
    }
    func humanOnlyScores(_ vector:[Double],excludingSession:String?=nil)->[(String,Double)] {
        scores(vector,excludingSession:excludingSession,includingAutomatic:false)
    }
    func scores(_ vector:[Double],excludingSession:String?,includingAutomatic:Bool)->[(String,Double)] {
        VoiceprintReferenceTable(archive:self,excludingSession:excludingSession,includingAutomatic:includingAutomatic).scores(vector)
    }
}

// Each person's references for one archive state with one meeting excluded.
// Selecting them re-runs the ledger eligibility grouping for every person, so
// a caller that scores many spans builds the table once. Scores are the same
// as rebuilding it for every span, which backs up the serial voice queue.
struct VoiceprintReferenceTable {
    private let rows:[(id:String,vectors:[[Double]])]
    init(archive:VoiceprintArchive,excludingSession:String?,includingAutomatic:Bool) {
        self=VoiceprintReferenceProjection(archive:archive,includingAutomatic:includingAutomatic).table(excludingSession:excludingSession)
    }
    fileprivate init(rows:[(id:String,vectors:[[Double]])]) {self.rows=rows}
    func scores(_ vector:[Double])->[(String,Double)] {
        rows.compactMap {row in
            let scores=row.vectors.map{voiceprintDot(vector,$0)}.sorted(by:>)
            guard scores.count>=3 else{return nil}
            // Two examples must agree; one exceptionally similar sample cannot win alone.
            return (row.id,(scores[0]+scores[1])/2)
        }.sorted{$0.1>$1.1}
    }
}
// One archive state's reference tables for any excluded meeting. Excluding a
// meeting changes only the people who have samples in it, so everyone else
// shares one row, and each pair of a person's confirmations is compared once
// however many meetings are excluded. Every table equals one built alone.
// Not thread-safe: one owner at a time.
final class VoiceprintReferenceProjection {
    private final class Person {
        let original:[VoiceprintSample],manual:[VoiceprintSample],automatic:[VoiceprintSample]
        let sessions:Set<String>
        // 0 unknown, 1 similar, 2 not similar; symmetric over `manual`.
        var similar:[UInt8]
        var shared:[[Double]]?
        init(original:[VoiceprintSample],manual:[VoiceprintSample],automatic:[VoiceprintSample]) {
            self.original=original;self.manual=manual;self.automatic=automatic
            sessions=Set(original.map(\.session)).union(manual.map(\.session)).union(automatic.map(\.session))
            similar=[UInt8](repeating:0,count:manual.count*manual.count)
        }
    }
    private let archive:VoiceprintArchive
    private let includingAutomatic:Bool
    private var people:[Person?]
    // Pairs of confirmations actually compared; a pair is compared once per projection.
    private(set) var comparisons=0
    init(archive:VoiceprintArchive,includingAutomatic:Bool) {
        self.archive=archive;self.includingAutomatic=includingAutomatic
        people=[Person?](repeating:nil,count:archive.people.count)
    }
    func table(excludingSession:String?)->VoiceprintReferenceTable {
        // Disabled voices remain negative comparisons, so opting one out
        // cannot make a similar enabled person win by default.
        VoiceprintReferenceTable(rows:archive.people.indices.map{(archive.people[$0].id,vectors($0,excludingSession:excludingSession))})
    }
    private func person(_ index:Int)->Person {
        if let known=people[index] {return known}
        let p=archive.people[index]
        let next:Person
        if let ledger=archive.learning {
            // The validated ledger bounds human evidence. Automatic evidence
            // retains its separate cap and can never evict human references.
            let automatic=includingAutomatic ? Array(activeAutomaticVoiceSamples(archive:archive,personID:p.id).prefix(voiceprintMaximumAutomaticSamplesPerPerson)) : []
            let manual=ledger.contributions.filter {
                $0.personID==p.id && $0.automatic==nil &&
                !ledger.revokedConfirmationIDs.contains($0.confirmationID)
            }.flatMap(\.samples)
            next=Person(original:ledger.baseline.first{$0.id==p.id}?.samples ?? [],manual:manual,automatic:automatic)
        } else {
            next=Person(original:p.samples,manual:[],automatic:[])
        }
        people[index]=next
        return next
    }
    private func vectors(_ index:Int,excludingSession:String?)->[[Double]] {
        let person=person(index)
        guard let session=excludingSession,person.sessions.contains(session) else {
            if let shared=person.shared {return shared}
            let shared=references(person,excludingSession:nil)
            person.shared=shared
            return shared
        }
        return references(person,excludingSession:session)
    }
    private func references(_ person:Person,excludingSession:String?)->[[Double]] {
        let original=person.original.filter{$0.session != excludingSession}
        // The twelve-sample display/storage projection can evict an older
        // recording condition. Match against the ledger's eligible human
        // evidence instead. Exclude this meeting before eligibility checks,
        // so a newly confirmed voice cannot help recognize itself.
        var unique:[Int]=[]
        for index in person.manual.indices where person.manual[index].session != excludingSession {
            let sample=person.manual[index]
            if !unique.contains(where:{voiceSampleOverlap(person.manual[$0],sample)}) {unique.append(index)}
        }
        let width=person.manual.count
        let learned=learnedVoiceIndices(count:unique.count) {a,b in
            let i=unique[a],j=unique[b]
            let known=person.similar[i*width+j]
            if known != 0 {return known==1}
            let value:UInt8=voiceSimilarity(person.manual[i],person.manual[j])>=0.60 ? 1:2
            comparisons+=1
            person.similar[i*width+j]=value;person.similar[j*width+i]=value
            return value==1
        }.map{person.manual[unique[$0]]}
        let human=original+learned.filter {sample in
            !original.contains(where:{voiceSampleOverlap($0,sample)})
        }
        return uniqueVoiceSamples(human+person.automatic).filter{$0.session != excludingSession}.map(\.vector)
    }
}
// The same left-to-right sum as zip/reduce, without per-element iterators.
func voiceprintDot(_ a:[Double],_ b:[Double])->Double {
    a.withUnsafeBufferPointer {x in b.withUnsafeBufferPointer {y in
        // Release builds are unoptimized; a range iterator here dominated matching.
        var total=0.0,i=0
        let n=min(x.count,y.count)
        while i<n {total+=x[i]*y[i];i+=1}
        return total
    }}
}
func voiceprintArchiveFingerprint(_ archive:VoiceprintArchive)->String {
    let ledger=archive.learning
    return "\(archive.revision)|\(archive.partition)|\(ledger?.contributions.count ?? -1)|\(ledger?.revokedConfirmationIDs.count ?? -1)|"+(ledger?.contributions.map(\.confirmationID).joined(separator:",") ?? "")+"|"+archive.people.map{"\($0.id):\($0.enabled):\($0.samples.count)"}.joined(separator:",")
}
// Matchers on the voice queue share one table per archive state and meeting.
final class VoiceprintReferenceCache {
    private let lock=NSLock()
    private var key:String?
    private var table:VoiceprintReferenceTable?
    func table(for archive:VoiceprintArchive,excludingSession session:String)->VoiceprintReferenceTable {
        let fingerprint=voiceprintArchiveFingerprint(archive)+"|"+session
        lock.lock();defer{lock.unlock()}
        if key==fingerprint,let table {return table}
        let next=VoiceprintReferenceTable(archive:archive,excludingSession:session,includingAutomatic:true)
        key=fingerprint;table=next
        return next
    }
}

// Group identity compares the mean voice of one session group with each
// person's human reference centroid.
// Only a person whose references span at least two other meetings can be named
// this way; single-meeting enrollments keep the strict per-span rule because a
// one-condition reference attracted unregistered voices in the evaluation.
// A shown name now stays, so the first recognition is held to more: in replay
// the one stranger who got a name scored 0.63. Between the two limits the app
// asks ("可能是") instead of naming.
let voiceprintGroupCentroidThreshold=0.64
let voiceprintGroupAskThreshold=0.62
let voiceprintGroupCentroidMargin=0.10
let voiceprintGroupOutlierFloor=0.50
// A few spans off the group's centre (a cough, a laugh, crosstalk) do not make
// it two people. Two such spans that agree with each other might: then only the
// spans near the centre are named, as before.
let voiceprintGroupKeptShare=0.75
// Keeping a name that is already shown asks less than giving it: the group must
// still sound like that person, and nobody else may sound closer.
let voiceprintHoldFloor=0.50
let voiceprintHoldMargin=0.03
// The threshold excludes weak matches across slots on the same channel.
// The margin is against the next named person on that channel.
let voiceprintSessionLinkThreshold=0.80
let voiceprintSessionLinkMargin=0.10
let voiceprintSessionLinkHoldSlack=0.15
// Comparing microphone and computer audio needs a separate threshold because
// a single voice can score lower across capture sources.
let voiceprintSessionCrossLinkThreshold=0.55
// A person known only from the other kind of audio, from at least two meetings
// (one attracted an unregistered voice in replay, the same lesson as above).
// Only ever a question ("可能是"), which one click turns into this new scene.
let voiceprintCrossSceneThreshold=0.50
let voiceprintCrossSceneMargin=0.10
struct VoiceprintGroupCentroidScore:Equatable {let id:String;let score:Double;let sessions:Int}
final class VoiceprintCentroidTable {
    private let order:[String]
    private let sums:[String:[String:(vector:[Double],count:Int)]]
    private let scenes:[String:[String:[String:(vector:[Double],count:Int)]]]
    // Human references only: baseline plus unrevoked manual confirmations, never
    // automatic support or the bounded 12-sample view. Audio claimed by two
    // people is ambiguous and left out.
    init(archive:VoiceprintArchive) {
        let ids=Set(archive.people.map(\.id))
        var rows:[(String,VoiceprintSample)]=[]
        var bySession:[String:[Int]]=[:]
        func add(_ id:String,_ sample:VoiceprintSample,samePersonOnly:Bool) {
            let clash=(bySession[sample.session] ?? []).contains{i in voiceSampleOverlap(rows[i].1,sample) && (!samePersonOnly || rows[i].0==id)}
            guard !clash else{return}
            bySession[sample.session,default:[]].append(rows.count);rows.append((id,sample))
        }
        if let ledger=archive.learning {
            for person in ledger.baseline {for sample in person.samples {add(person.id,sample,samePersonOnly:false)}}
            for contribution in ledger.contributions where contribution.automatic==nil && !ledger.revokedConfirmationIDs.contains(contribution.confirmationID) {
                for sample in contribution.samples {add(contribution.personID,sample,samePersonOnly:true)}
            }
        } else {
            for person in archive.people {for sample in person.samples {add(person.id,sample,samePersonOnly:false)}}
        }
        var sums:[String:[String:(vector:[Double],count:Int)]]=[:]
        var scenes:[String:[String:[String:(vector:[Double],count:Int)]]]=[:]
        for row in rows where ids.contains(row.0) {
            let owners=Set((bySession[row.1.session] ?? []).filter{voiceSampleOverlap(rows[$0].1,row.1)}.map{rows[$0].0})
            guard owners.count==1 else{continue}
            var entry=sums[row.0,default:[:]][row.1.session] ?? (vector:[Double](repeating:0,count:row.1.vector.count),count:0)
            for i in entry.vector.indices {entry.vector[i]+=row.1.vector[i]}
            entry.count+=1
            sums[row.0,default:[:]][row.1.session]=entry
            let channel=VoiceprintAcousticContext.channel(for:row.1.source)
            var scene=scenes[row.0,default:[:]][channel,default:[:]][row.1.session] ?? (vector:[Double](repeating:0,count:row.1.vector.count),count:0)
            for i in scene.vector.indices {scene.vector[i]+=row.1.vector[i]}
            scene.count+=1
            scenes[row.0,default:[:]][channel,default:[:]][row.1.session]=scene
        }
        self.sums=sums;self.scenes=scenes;self.order=archive.people.map(\.id)
    }
    func sceneSampleCount(_ id:String,channel:String,excludingSession:String)->Int {
        (scenes[id]?[channel] ?? [:]).filter{$0.key != excludingSession}.values.reduce(0){$0+$1.count}
    }
    func sceneSessions(_ id:String,channel:String,excludingSession:String)->Int {
        (scenes[id]?[channel] ?? [:]).keys.filter{$0 != excludingSession}.count
    }
    // Each person's references from one kind of audio only.
    func sceneScores(_ vector:[Double],channel:String,excludingSession:String)->[(id:String,score:Double)] {
        order.compactMap { id -> (id:String,score:Double)? in
            var total=[Double](repeating:0,count:vector.count),count=0
            for (session,entry) in scenes[id]?[channel] ?? [:] where session != excludingSession {
                for i in total.indices {total[i]+=entry.vector[i]}
                count+=entry.count
            }
            let norm=sqrt(total.reduce(0){$0+$1*$1})
            guard count>=3,norm>1e-12 else{return nil}
            return (id,voiceprintDot(total,vector)/norm)
        }.sorted{$0.score>$1.score}
    }
    // Score without access to text, names, or the expected answer. A
    // dissimilar span or a competing voice makes the entire reply ineligible.
    func replyWinner(_ vectors:[[Double]],excludingSession session:String)->String? {
        guard vectors.count>=3 else{return nil}
        let center=voiceprintCentre(vectors)
        guard vectors.allSatisfy({voiceprintDot($0,center)>=voiceprintGroupOutlierFloor}) else{return nil}
        let ranked=scores(center,excludingSession:session)
        guard let best=ranked.first,best.score>=voiceprintCrossSceneThreshold,
              best.score-(ranked.dropFirst().first?.score ?? 0)>=voiceprintCrossSceneMargin,
              vectors.allSatisfy({scores($0,excludingSession:session).first?.id==best.id}) else{return nil}
        return best.id
    }
    func scores(_ vector:[Double],excludingSession:String)->[VoiceprintGroupCentroidScore] {
        order.compactMap { id -> VoiceprintGroupCentroidScore? in
            guard let sessions=sums[id] else{return nil}
            var total=[Double](repeating:0,count:vector.count),count=0,used=0
            for (session,entry) in sessions where session != excludingSession && entry.count>0 {
                for i in total.indices {total[i]+=entry.vector[i]}
                count+=entry.count;used+=1
            }
            let norm=sqrt(total.reduce(0){$0+$1*$1})
            guard count>=3,norm>1e-12 else{return nil}
            return VoiceprintGroupCentroidScore(id:id,score:zip(total,vector).reduce(0){$0+$1.0*$1.1}/norm,sessions:used)
        }.sorted{$0.score>$1.score}
    }
}
// One table per archive state; matchers on the voice queue share the cache.
final class VoiceprintCentroidCache {
    private let lock=NSLock()
    private var key:String?
    private var table:VoiceprintCentroidTable?
    func table(for archive:VoiceprintArchive)->VoiceprintCentroidTable {
        let fingerprint=voiceprintArchiveFingerprint(archive)
        lock.lock();defer{lock.unlock()}
        if key==fingerprint,let table {return table}
        let next=VoiceprintCentroidTable(archive:archive)
        key=fingerprint;table=next
        return next
    }
}
// Which voices.json is on disk: its identity, size and times. Every save swaps in
// a new file, so any write by anyone shows up as a different stamp.
struct VoiceprintArchiveStamp:Equatable {
    let device:Int64;let inode:UInt64;let size:Int64
    let modified:Int;let modifiedNanoseconds:Int;let changed:Int;let changedNanoseconds:Int
}
// Counts full reads of one store (copies share it), for offline checks.
final class VoiceprintArchiveReadCounter {
    private let lock=NSLock();private var count=0
    var value:Int {lock.lock();defer{lock.unlock()};return count}
    func increment() {lock.lock();count+=1;lock.unlock()}
}
struct VoiceprintArchiveStore {
    let folder:URL;let domain:String
    let reads=VoiceprintArchiveReadCounter()
    var file:URL {folder.appendingPathComponent("voices.json")}
    /// nil when the file is absent or anything is not a plain file/folder; callers then read normally.
    func stamp()->VoiceprintArchiveStamp? {
        var folderInfo=stat(),info=stat()
        guard lstat(folder.path,&folderInfo)==0,(folderInfo.st_mode & S_IFMT)==S_IFDIR,
              lstat(file.path,&info)==0,(info.st_mode & S_IFMT)==S_IFREG else{return nil}
        return VoiceprintArchiveStamp(device:Int64(info.st_dev),inode:UInt64(info.st_ino),size:Int64(info.st_size),
            modified:Int(info.st_mtimespec.tv_sec),modifiedNanoseconds:Int(info.st_mtimespec.tv_nsec),
            changed:Int(info.st_ctimespec.tv_sec),changedNanoseconds:Int(info.st_ctimespec.tv_nsec))
    }
    func load()throws->VoiceprintArchive? {
        guard FileManager.default.fileExists(atPath:file.path) else{return nil}
        reads.increment()
        guard try folder.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true,
              try file.resourceValues(forKeys:[.isSymbolicLinkKey,.fileSizeKey]).isSymbolicLink != true,
              (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=voiceprintMaximumFileBytes else{throw ProfileStoreError.invalid}
        return try JSONDecoder().decode(VoiceprintArchive.self,from:Data(contentsOf:file)).validated(domain:domain)
    }
    /// Returns the stamp of the file this call wrote (read under the archive lock), or nil if nothing was replaced.
    @discardableResult
    func save(_ archive:VoiceprintArchive,expectedRevision:Int?=nil,expectAbsent:Bool=false,commitGate:((()throws->Void)throws->Void)?=nil)throws->VoiceprintArchiveStamp? {
        _ = try archive.validated(domain:domain)
        if FileManager.default.fileExists(atPath:folder.path) {guard try folder.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else{throw ProfileStoreError.invalid}}
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let lockPath=folder.appendingPathComponent(".voices.lock").path
        let descriptor=open(lockPath,O_CREAT|O_RDWR|O_NOFOLLOW,0o600)
        guard descriptor>=0 else{throw ProfileStoreError.invalid}
        defer{flock(descriptor,LOCK_UN);close(descriptor)}
        guard flock(descriptor,LOCK_EX)==0 else{throw ProfileStoreError.invalid}
        if expectAbsent,FileManager.default.fileExists(atPath:file.path) {throw ProfileStoreError.invalid}
        if let expectedRevision {guard try load()?.revision==expectedRevision else{throw ProfileStoreError.invalid}}
        if FileManager.default.fileExists(atPath:file.path) {guard try file.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else{throw ProfileStoreError.invalid}}
        // Write through a restricted temporary file; Foundation atomic defaults
        // can otherwise briefly expose the feature file with umask permissions.
        let temp=folder.appendingPathComponent(".voices-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:temp)}
        let data=try JSONEncoder().encode(archive)
        guard data.count<=voiceprintMaximumFileBytes else{throw VoiceprintLearningError.capacity}
        guard FileManager.default.createFile(atPath:temp.path,contents:data,attributes:[.posixPermissions:0o600]) else{throw ProfileStoreError.invalid}
        let replacingExisting=FileManager.default.fileExists(atPath:file.path)
        var replaced=false
        let replace = {
            if replacingExisting {_ = try FileManager.default.replaceItemAt(self.file,withItemAt:temp)}else{try FileManager.default.moveItem(at:temp,to:self.file)}
            replaced=true
        }
        // Optional cancellation gate covers only atomic replacement. Encoding,
        // temporary-file writes and the archive's CAS lock stay outside it.
        if let commitGate {try commitGate(replace)}else{try replace()}
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:folder.path)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        // Still under the lock and after chmod (which moves ctime): this is the file just written.
        return replaced ? stamp():nil
    }
}
struct VoiceprintEvidenceRef:Codable,Equatable {
    let id:String;let revision:Int
}
struct VoiceprintRecommendation:Equatable {
    let personID:String;let name:String;let archiveRevision:Int;let evidenceCount:Int
    let support:[VoiceprintEvidenceRef]
    let groupConsistent:Bool
    let recognizedSupport:[VoiceprintEvidenceRef]?
    // A roll-call question is live UI only. Never persist or learn from it.
    var invitationID:String?=nil
    init(personID:String,name:String,archiveRevision:Int,evidenceCount:Int,support:[VoiceprintEvidenceRef]=[],groupConsistent:Bool=true,recognizedSupport:[VoiceprintEvidenceRef]?=nil) {
        self.personID=personID;self.name=name;self.archiveRevision=archiveRevision;self.evidenceCount=evidenceCount;self.support=support;self.groupConsistent=groupConsistent;self.recognizedSupport=recognizedSupport
    }
}
struct VoiceprintVerdict {
    let candidate:VoiceprintRecommendation?
    /// Clear spans of two different people: this voice gets no automatic name.
    let conflict:Bool
    /// Not enough to judge by. Whatever is shown stays.
    let undecided:Bool
}
func voiceprintCentre(_ vectors:[[Double]])->[Double] {
    guard let first=vectors.first else{return []}
    var total=[Double](repeating:0,count:first.count)
    for vector in vectors {for i in total.indices {total[i]+=vector[i]}}
    let norm=sqrt(total.reduce(0){$0+$1*$1})
    return norm>1e-12 ? total.map{$0/norm}:total
}
struct VoiceprintEvidence {
    let id:String;let revision:Int;let key:SessionSpeakerKey;let start:Double;let end:Double;let vector:[Double];let context:VoiceprintAcousticContext
    static func events(from parent:[String:Any],domain:String)->[[String:Any]] {
        // A qualified whole sentence wins; never double-count its child audio.
        if from(parent,domain:domain) != nil {return [parent]}
        guard let id=parent["segment_id"] as? String else{return []}
        return TranscriptTimeline.speakerRuns(parent).compactMap {run in
            var item=run
            for field in ["session","source_id","epoch","track","revision","final","end_time_known","quality_flags","voice_acoustic_context"] {item[field]=parent[field]}
            item["segment_id"]=TranscriptTimeline.runID(parent:id,run:run)
            return from(item,domain:domain)==nil ? nil:item
        }
    }
    static func from(_ event:[String:Any],domain:String)->Self? {
        guard event["final"] as? Bool==true,event["end_time_known"] as? Bool==true,
              (event["quality_flags"] as? [String] ?? []).isEmpty,
              let key=SessionSpeakerKey.from(event),
              (event["speaker"] as? [String:Any])?["basis"] as? String=="anonymous_cluster",
              let id=event["segment_id"] as? String,let revision=event["revision"] as? Int,revision>=0,
              let f=event["identity_features"] as? [String:Any],
              f["partition"] as? String==SpeakerEmbeddingBackend.partition,f["input_kind"] as? String==domain,
              f["quality_gate"] as? String=="single_model_slot_asr_final_unclipped",
              f["source_id"] as? String==key.source,f["epoch"] as? String==key.epoch,
              let start=f["evidence_start"] as? Double,let end=f["evidence_end"] as? Double,
              let lo=event["start"] as? Double,let hi=event["end"] as? Double,
              start.isFinite,end.isFinite,start>=lo-1e-6,end<=hi+1e-6,(1.9...4.01).contains(end-start),
              let vector=f["values"] as? [Double],VoiceprintArchive.validVector(vector) else{return nil}
        var context=VoiceprintAcousticContext(channel:VoiceprintAcousticContext.channel(for:key.source))
        if let raw=event["voice_acoustic_context"] as? [String:Any] {
            guard let data=try? JSONSerialization.data(withJSONObject:raw),let decoded=try? JSONDecoder().decode(VoiceprintAcousticContext.self,from:data),decoded.valid,decoded.channel==context.channel else{return nil}
            context=decoded
        }
        return Self(id:id,revision:revision,key:key,start:start,end:end,vector:vector,context:context)
    }
}
struct VoiceprintMatcher {
    var archive:VoiceprintArchive?
    init(archive:VoiceprintArchive?=nil) {self.archive=archive}
    private let centroids=VoiceprintCentroidCache()
    private let references=VoiceprintReferenceCache()
    private func referenceScores(_ vector:[Double],_ archive:VoiceprintArchive,excluding session:String)->[(String,Double)] {
        references.table(for:archive,excludingSession:session).scores(vector)
    }
    private var evidence:[SessionSpeakerKey:[VoiceprintEvidence]]=[:]
    private var byID:[String:SessionSpeakerKey]=[:]
    private var byParent:[String:Set<String>]=[:]
    private var ignored=Set<SessionSpeakerKey>()
    var addresses:[String:String]=[:]
    private var invitation:MeetingRollCall?
    private var latestVoiceTime=0.0
    private(set) var session:String?
    mutating func reset(session:String?) {self.session=session;evidence=[:];byID=[:];byParent=[:];ignored=[];invitation=nil;latestVoiceTime=0}
    mutating func dismiss(_ key:SessionSpeakerKey) {ignored.insert(key)}
    mutating func remove(_ id:String) {
        if invitation?.parent==id {invitation=nil}
        if let children=byParent.removeValue(forKey:id) {for child in children where child != id {remove(child)}}
        if let key=byID.removeValue(forKey:id) {evidence[key]?.removeAll{$0.id==id}}
    }
    mutating func observe(_ event:[String:Any],domain:String)->Set<SessionSpeakerKey> {
        var changed=Set<SessionSpeakerKey>()
        guard event["session"] as? String==session else{return changed}
        if let id=event["segment_id"] as? String,let old=byID[id] {changed.insert(old);remove(id)}
        guard let value=VoiceprintEvidence.from(event,domain:domain),evidence.count<128 || evidence[value.key] != nil else{return changed}
        var rows=evidence[value.key] ?? []
        if !rows.contains(where:{$0.start<value.end && $0.end>value.start}) {
            rows.append(value);if rows.count>8 {let old=rows.removeFirst();byID.removeValue(forKey:old.id)}
            evidence[value.key]=rows;byID[value.id]=value.key
        }
        changed.insert(value.key);return changed
    }
    mutating func observeParent(_ event:[String:Any],domain:String)->Set<SessionSpeakerKey> {
        guard event["session"] as? String==session,let parent=event["segment_id"] as? String else{return []}
        var changed=Set<SessionSpeakerKey>()
        for id in (byParent[parent] ?? []).union([parent]) {if let key=byID[id] {changed.insert(key)}}
        let previous=invitation
        remove(parent)
        if event["final"] as? Bool==true,let end=event["end"] as? Double,end.isFinite {
            latestVoiceTime=max(latestVoiceTime,end)
            if let text=event["text"] as? String,let start=event["start"] as? Double,
               start >= (invitation?.start ?? 0),let source=event["source_id"] as? String,isTranscriptAudioTrack(source) {
                // A later call, including an unresolved redirect, supersedes the last one.
                if let heard=MeetingRollCall.address(text) {
                    invitation=MeetingRollCall.cue(event,heard:heard,people:archive?.people ?? [],addresses:addresses)
                } else if let cue=invitation,source==cue.caller.source,MeetingRollCall.withdrawn(text) {invitation=nil}
            }
            if let cue=invitation,latestVoiceTime-cue.start>75 {invitation=nil}
        }
        // Another responder or a revised turn can invalidate an earlier question.
        var children=Set<String>()
        for item in VoiceprintEvidence.events(from:event,domain:domain) {
            changed.formUnion(observe(item,domain:domain))
            if let id=item["segment_id"] as? String,byID[id] != nil {children.insert(id)}
        }
        if previous?.parent != invitation?.parent || previous?.parent==parent {
            changed.formUnion(evidence.keys)
        } else if let cue=invitation,changed.contains(where:{cue.caller.sameScope($0) && cue.caller != $0}) {
            changed.formUnion(evidence.keys.filter{cue.caller.sameScope($0)})
        }
        if !children.isEmpty {byParent[parent]=children}
        byParent=byParent.filter{$0.value.contains(where:{byID[$0] != nil})}
        return changed
    }
    /// A question only, after the usual recognizer abstains. A short
    /// acknowledgement is not a handoff. Require three independent windows
    /// from the first different voice and a clear lead over the full bank.
    func rollCallQuestion(_ key:SessionSpeakerKey)->VoiceprintRecommendation? {
        guard let cue=invitation,key.sameScope(cue.caller),key != cue.caller,
              !ignored.contains(key),let archive,let rows=evidence[key],
              let person=archive.people.first(where:{$0.enabled && $0.id==cue.personID}) else{return nil}
        let reply=rows.filter{$0.start>=cue.start && $0.end<=cue.start+75}.sorted{$0.start<$1.start}
        guard reply.count>=3,let first=reply.first,first.start-cue.start<=25,
              !evidence.contains(where:{other,spans in
                  other.sameScope(key) && other != key && other != cue.caller &&
                      spans.contains{$0.start>=cue.start && $0.start<=reply[2].end}
              }) else{return nil}
        let table=centroids.table(for:archive)
        guard table.replyWinner(reply.map(\.vector),excludingSession:key.session)==person.id else{return nil}
        var question=VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,
            evidenceCount:reply.count,support:reply.prefix(8).map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)},groupConsistent:false)
        question.invitationID=cue.parent
        return question
    }
    func recommendation(_ key:SessionSpeakerKey)->VoiceprintRecommendation? {
        guard key.session==session,!ignored.contains(key),let archive,let rows=evidence[key],rows.count>=3 else{return nil}
        // A group name also covers clear rows that do not match any saved
        // person. They must agree acoustically with the whole group; otherwise
        // an unregistered second voice would silently inherit a known name.
        // Use the existing enrollment consistency gate, without weakening the
        // identity score/margin. This is temporary insufficiency, not a known
        // identity conflict: revised evidence can restore the recommendation.
        for i in rows.indices {for j in rows.indices where j>i {
            guard zip(rows[i].vector,rows[j].vector).reduce(0.0,{$0+$1.0*$1.1})>=0.60 else{return nil}
        }}
        var predictions:[String]=[];var support:[VoiceprintEvidenceRef]=[]
        for row in rows {
            let scores=referenceScores(row.vector,archive,excluding:key.session)
            guard let best=scores.first,best.1>=0.60,best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 else{continue}
            predictions.append(best.0);support.append(VoiceprintEvidenceRef(id:row.id,revision:row.revision))
        }
        // A conflicting clear voice invalidates the whole group recommendation.
        guard predictions.count==rows.count,Set(predictions).count==1,
              let person=archive.people.first(where:{$0.id==predictions[0] && $0.enabled}) else{return nil}
        return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:predictions.count,support:Array(support.prefix(8)))
    }
    func conflictingEvidence(_ key:SessionSpeakerKey)->Bool {
        guard let archive,let rows=evidence[key] else{return false}
        let predictions=rows.compactMap {row -> String? in
            let scores=referenceScores(row.vector,archive,excluding:key.session)
            guard let best=scores.first,best.1>=0.60,best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 else{return nil}
            return best.0
        }
        return Set(predictions).count>1
    }
    // The group's mean voice against human reference centroids. Spans far from
    // the group's own centre stay unnamed; if any are dropped, only the kept
    // spans are named. A clear voice of another person still withholds it.
    func groupCentroidRecommendation(_ key:SessionSpeakerKey,asking:Bool=false)->VoiceprintRecommendation? {
        guard key.session==session,!ignored.contains(key),let archive,let rows=evidence[key],rows.count>=3,!conflictingEvidence(key) else{return nil}
        let first=voiceprintCentre(rows.map(\.vector))
        let kept=rows.filter{zip($0.vector,first).reduce(0.0,{$0+$1.0*$1.1})>=voiceprintGroupOutlierFloor}
        guard kept.count>=3 else{return nil}
        let scores=centroids.table(for:archive).scores(voiceprintCentre(kept.map(\.vector)),excludingSession:key.session)
        guard let best=scores.first,best.sessions>=2,best.score>=(asking ? voiceprintGroupAskThreshold:voiceprintGroupCentroidThreshold),
              best.score-(scores.dropFirst().first?.score ?? 0)>=voiceprintGroupCentroidMargin,
              let person=archive.people.first(where:{$0.id==best.id && $0.enabled}) else{return nil}
        // Any span that alone clearly matches someone else marks a mixed group.
        for row in rows {
            let single=referenceScores(row.vector,archive,excluding:key.session)
            if let top=single.first,top.0 != person.id,top.1>=0.60,top.1-(single.dropFirst().first?.1 ?? 0)>=0.14 {return nil}
        }
        let refs=kept.map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)}
        if asking {return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:kept.count,support:Array(refs.prefix(8)),groupConsistent:false)}
        if groupIsOneVoice(rows,kept:kept) {
            return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:kept.count,support:Array(refs.prefix(8)))
        }
        return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:kept.count,support:Array(refs.prefix(8)),groupConsistent:false,recognizedSupport:Array(refs.prefix(24)))
    }
    private func groupIsOneVoice(_ rows:[VoiceprintEvidence],kept:[VoiceprintEvidence])->Bool {
        guard kept.count<rows.count else{return true}
        guard Double(kept.count)>=Double(rows.count)*voiceprintGroupKeptShare else{return false}
        let ids=Set(kept.map(\.id)),off=rows.filter{!ids.contains($0.id)}
        return !off.indices.contains{i in off.indices.contains{j in j>i && voiceprintDot(off[i].vector,off[j].vector)>=0.60}}
    }
    // The same decision for a name already shown (see voiceprintHoldFloor).
    private func held(_ key:SessionSpeakerKey,personID:String)->VoiceprintRecommendation? {
        guard let archive,let person=archive.people.first(where:{$0.id==personID && $0.enabled}),
              let rows=evidence[key],rows.count>=3,!conflictingEvidence(key) else{return nil}
        let first=voiceprintCentre(rows.map(\.vector)),kept=rows.filter{voiceprintDot($0.vector,first)>=voiceprintGroupOutlierFloor}
        guard kept.count>=3 else{return nil}
        let scores=centroids.table(for:archive).scores(voiceprintCentre(kept.map(\.vector)),excludingSession:key.session)
        guard let own=scores.first(where:{$0.id==personID})?.score,own>=voiceprintHoldFloor,
              own-(scores.first{$0.id != personID}?.score ?? 0)>=voiceprintHoldMargin else{return nil}
        for row in rows {
            let single=referenceScores(row.vector,archive,excluding:key.session)
            if let top=single.first,top.0 != personID,top.1>=0.60,top.1-(single.dropFirst().first?.1 ?? 0)>=0.14 {return nil}
        }
        return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:kept.count,
            support:kept.prefix(8).map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)})
    }
    /// Every automatic name, live or after the meeting, comes from here.
    /// `shown` holds the person each voice is already shown as.
    func verdict(_ key:SessionSpeakerKey,manualNames:[SessionSpeakerKey:String],shown:SessionAutoName?)->VoiceprintVerdict {
        if conflictingEvidence(key) {return VoiceprintVerdict(candidate:suggestion(key),conflict:true,undecided:false)}
        let fresh=suggestion(key)
        if let fresh,fresh.groupConsistent {return VoiceprintVerdict(candidate:fresh,conflict:false,undecided:false)}
        let judged=(evidence[key]?.count ?? 0)>=3
        if let shown {
            if !judged {return VoiceprintVerdict(candidate:nil,conflict:false,undecided:true)}
            let known=archive?.people.contains{$0.id==shown.personID && $0.enabled}==true
            if known,shown.recognizedSupport==nil,let kept=held(key,personID:shown.personID) {return VoiceprintVerdict(candidate:kept,conflict:false,undecided:false)}
            // Lines named one by one were each judged on their own sound; newer
            // lines that match nobody do not unname them.
            if known,shown.recognizedSupport != nil,fresh==nil,sessionLink(key,manualNames:manualNames)==nil {return VoiceprintVerdict(candidate:nil,conflict:false,undecided:true)}
            if !known,let linked=sessionLink(key,manualNames:manualNames) ?? sessionLink(key,manualNames:manualNames,holding:shown.personID) {return VoiceprintVerdict(candidate:linked,conflict:false,undecided:false)}
        }
        return VoiceprintVerdict(candidate:fresh ?? sessionLink(key,manualNames:manualNames),conflict:false,undecided:false)
    }
    // A mixed group never receives a group-wide name. Once three independent
    // spans agree, only individually qualified, coherent spans may be named.
    // Automatic learning passes groupCentroid:false so new references still
    // come only from spans that pass the strict per-span rule.
    func suggestion(_ key:SessionSpeakerKey,groupCentroid:Bool=true)->VoiceprintRecommendation? {
        if let complete=recommendation(key) {return complete}
        if groupCentroid,let group=groupCentroidRecommendation(key) {return group}
        if let partial=partialSuggestion(key) {return partial}
        return groupCentroid ? groupCentroidRecommendation(key,asking:true) ?? crossSceneSuggestion(key):nil
    }
    // Someone so far heard only on the other kind of audio, so this scene has
    // nothing of theirs to compare with. Asked, not asserted: no name is shown
    // until a click, and that click is what adds the scene to the library.
    private func crossSceneSuggestion(_ key:SessionSpeakerKey)->VoiceprintRecommendation? {
        guard key.session==session,!ignored.contains(key),let archive,let rows=evidence[key],rows.count>=3,!conflictingEvidence(key) else{return nil}
        let own=VoiceprintAcousticContext.channel(for:key.source),other=own=="microphone" ? "system":"microphone"
        let first=voiceprintCentre(rows.map(\.vector)),kept=rows.filter{voiceprintDot($0.vector,first)>=voiceprintGroupOutlierFloor}
        guard kept.count>=3 else{return nil}
        let table=centroids.table(for:archive),scores=table.sceneScores(voiceprintCentre(kept.map(\.vector)),channel:other,excludingSession:key.session)
        guard let best=scores.first,best.score>=voiceprintCrossSceneThreshold,
              best.score-(scores.dropFirst().first?.score ?? 0)>=voiceprintCrossSceneMargin,
              table.sceneSampleCount(best.id,channel:own,excludingSession:key.session)<3,
              table.sceneSessions(best.id,channel:other,excludingSession:key.session)>=2,
              let person=archive.people.first(where:{$0.id==best.id && $0.enabled}) else{return nil}
        return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:kept.count,support:kept.prefix(8).map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)},groupConsistent:false)
    }
    private func partialSuggestion(_ key:SessionSpeakerKey)->VoiceprintRecommendation? {
        guard key.session==session,!ignored.contains(key),let archive,let rows=evidence[key],!conflictingEvidence(key) else{return nil}
        let supported=rows.compactMap {row -> (VoiceprintEvidence,String)? in
            let scores=referenceScores(row.vector,archive,excluding:key.session)
            guard let best=scores.first,best.1>=0.60,best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 else{return nil}
            return (row,best.0)
        }
        guard supported.count>=3,Set(supported.map{$0.1}).count==1,
              let person=archive.people.first(where:{$0.id==supported[0].1 && $0.enabled}) else{return nil}
        var best:[VoiceprintEvidence]=[]
        func agrees(_ a:VoiceprintEvidence,_ b:VoiceprintEvidence)->Bool {
            zip(a.vector,b.vector).reduce(0.0,{$0+$1.0*$1.1})>=0.60
        }
        if supported.count<=8 {
            for mask in 1..<(1<<supported.count) where mask.nonzeroBitCount>=3 && mask.nonzeroBitCount>best.count {
                let subset=supported.indices.filter{mask & (1<<$0) != 0}.map{supported[$0].0}
                if subset.indices.allSatisfy({i in subset.indices.filter{$0>i}.allSatisfy{j in agrees(subset[i],subset[j])}}) {best=subset}
            }
        } else {
            // At most 24 spans: enumerate triples, then grow a coherent set up
            // to eight references. This finds every qualifying triple without
            // an exponential search or weakening any acoustic gate.
            for i in supported.indices {for j in supported.indices where j>i && agrees(supported[i].0,supported[j].0) {
                for k in supported.indices where k>j && agrees(supported[i].0,supported[k].0) && agrees(supported[j].0,supported[k].0) {
                    var subset=[supported[i].0,supported[j].0,supported[k].0]
                    for row in supported.map({$0.0}) where subset.count<8 && !subset.contains(where:{$0.id==row.id}) {
                        if subset.allSatisfy({agrees($0,row)}) {subset.append(row)}
                    }
                    if subset.count>best.count {best=subset}
                }
            }}
        }
        guard best.count>=3 else{return nil}
        let recognized=supported.map{$0.0}.filter{row in best.allSatisfy{agrees($0,row)}}
        return VoiceprintRecommendation(personID:person.id,name:person.name,archiveRevision:archive.revision,evidenceCount:best.count,support:best.map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)},groupConsistent:false,recognizedSupport:recognized.map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)})
    }
    // A person's voice can land in two slots of one meeting. Once a human names
    // one, another group whose mean voice clearly matches shows the same name.
    // Never a training label: only a person's own confirmation enrolls their
    // voice.
    func sessionLink(_ key:SessionSpeakerKey,manualNames:[SessionSpeakerKey:String],holding:String?=nil)->VoiceprintRecommendation? {
        // `holding` is the link already shown: keeping it asks less than making it.
        guard key.session==session,!ignored.contains(key),manualNames[key]==nil,let rows=evidence[key],rows.count>=3 else{return nil}
        let channel=VoiceprintAcousticContext.channel(for:key.source)
        let voice=voiceprintCentre(rows.map(\.vector))
        func best(sameChannel:Bool,threshold:Double)->(String,[SessionSpeakerKey],Double)? {
            var byName:[String:[SessionSpeakerKey]]=[:]
            for (other,name) in manualNames where other != key && other.session==key.session && (VoiceprintAcousticContext.channel(for:other.source)==channel)==sameChannel {byName[name,default:[]].append(other)}
            let threshold=holding==nil ? threshold:threshold-voiceprintSessionLinkHoldSlack,margin=holding==nil ? voiceprintSessionLinkMargin:voiceprintHoldMargin
            let scores=byName.compactMap { name,keys -> (String,[SessionSpeakerKey],Double)? in
                let references=keys.flatMap{evidence[$0] ?? []}
                guard references.count>=3 else{return nil}
                return (name,keys,voiceprintDot(voice,voiceprintCentre(references.map(\.vector))))
            }.sorted{$0.2>$1.2}
            guard let top=scores.first,top.2>=threshold,top.2-(scores.dropFirst().first?.2 ?? 0)>=margin,holding==nil || holding==linkID(top.1) else{return nil}
            return top
        }
        guard let best=best(sameChannel:true,threshold:voiceprintSessionLinkThreshold) ?? best(sameChannel:false,threshold:voiceprintSessionCrossLinkThreshold) else{return nil}
        return VoiceprintRecommendation(personID:linkID(best.1),name:best.0,archiveRevision:max(1,archive?.revision ?? 1),evidenceCount:rows.count,support:rows.suffix(8).map{VoiceprintEvidenceRef(id:$0.id,revision:$0.revision)})
    }
    // Stable across renames of the named person, so a correction carries over.
    private func linkID(_ keys:[SessionSpeakerKey])->String {
        let anchor=keys.map{[$0.source,$0.epoch,$0.identity].joined(separator:"|")}.sorted()[0]
        let hash=Array(historicalVoiceHash(Data(((session ?? "")+"|"+anchor).utf8)).prefix(32))
        return [hash[0..<8],hash[8..<12],hash[12..<16],hash[16..<20],hash[20..<32]].map{String($0)}.joined(separator:"-")
    }
    var evidencedKeys:[SessionSpeakerKey] {Array(evidence.keys)}
    mutating func importSavedEvidence(_ rows:[SavedVoiceRecognitionEvidence]) {
        for row in rows where row.key.session==session {
            guard evidence.count<128 || evidence[row.key] != nil,(evidence[row.key]?.count ?? 0)<24,byID.count<256 else{continue}
            let sample=row.sample
            guard !(evidence[row.key] ?? []).contains(where:{$0.id==row.id || ($0.start<sample.end && $0.end>sample.start)}) else{continue}
            evidence[row.key,default:[]].append(VoiceprintEvidence(id:row.id,revision:row.revision,key:row.key,start:sample.start,end:sample.end,vector:sample.vector,context:sample.context ?? VoiceprintAcousticContext(channel:VoiceprintAcousticContext.channel(for:sample.source))))
            byID[row.id]=row.key
        }
    }
    func enrollmentSamples(_ key:SessionSpeakerKey)->[VoiceprintSample] {
        guard key.session==session,let rows=evidence[key],rows.count>=3 else{return []}
        // All independent examples must agree acoustically; explicit naming
        // cannot turn a mixed anonymous cluster into a trusted voice profile.
        for i in rows.indices {for j in rows.indices where j>i {
            guard zip(rows[i].vector,rows[j].vector).reduce(0.0,{$0+$1.0*$1.1})>=0.60 else{return []}
        }}
        return rows.map{VoiceprintSample(session:key.session,source:key.source,epoch:key.epoch,start:$0.start,end:$0.end,vector:$0.vector,context:$0.context)}
    }
    func confirmationSamples(segmentIDs:[String])->[VoiceprintSample] {
        guard !segmentIDs.isEmpty,segmentIDs.count<=4096 else{return []}
        var selected:[VoiceprintSample]=[]
        for id in Array(Set(segmentIDs)).sorted() {
            guard let key=byID[id],key.session==session,
                  let row=evidence[key]?.first(where:{$0.id==id}) else{continue}
            let sample=VoiceprintSample(session:key.session,source:key.source,epoch:key.epoch,start:row.start,end:row.end,vector:row.vector,context:row.context)
            if !selected.contains(where:{voiceSampleOverlap($0,sample)}) {selected.append(sample)}
        }
        selected.sort{$0.start<$1.start}
        if selected.count>8 {selected=Array(selected.suffix(8))}
        for i in selected.indices {for j in selected.indices where j>i {
            guard voiceSimilarity(selected[i],selected[j])>=0.60 else{return []}
        }}
        return selected
    }
    var retainedEvidenceCount:Int {byID.count}
}

// Pure enrollment decision. Callers must obtain the name from an explicit
// person-level edit, never displayName, semantic suggestions or a restored file.
func archiveRememberingManualVoice(_ old:VoiceprintArchive?,name:String,key:SessionSpeakerKey,samples:[VoiceprintSample],domain:String,now:Date=Date())throws->VoiceprintArchive? {
    let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !name.isEmpty,name.count<=80,(3...8).contains(samples.count),
          samples.allSatisfy({$0.session==key.session && $0.source==key.source && $0.epoch==key.epoch}) else{return nil}
    var archive=old ?? VoiceprintArchive(schema:1,partition:SpeakerEmbeddingBackend.partition,inputKind:domain,revision:0,people:[])
    if let old {guard old.schema==1 else{throw VoiceprintLearningError.invalidConfirmation};_ = try old.validated(domain:domain)}
    let matches=archive.people.indices.filter{archive.people[$0].name==name}
    guard matches.count<=1 else{return nil}
    let index=matches.first
    if let index,!archive.people[index].enabled {return nil} // Explicit opt-out persists.
    let references=VoiceprintReferenceTable(archive:archive,excludingSession:nil,includingAutomatic:false)
    for sample in samples {
        guard VoiceprintArchive.validVector(sample.vector) else{return nil}
        let scores=references.scores(sample.vector)
        if let best=scores.first,best.1>=0.60,best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14,
           best.0 != index.map({archive.people[$0].id}) {return nil}
        // An explicit human confirmation may add a new microphone condition
        // whose timbre differs from old references. Internal agreement and no
        // strong different-person match remain required; matching stays strict.
    }
    for i in samples.indices {for j in samples.indices where j>i {
        guard zip(samples[i].vector,samples[j].vector).reduce(0.0,{$0+$1.0*$1.1})>=0.60 else{return nil}
    }}
    if let index {
        let person=archive.people[index]
        let additions=samples.filter {s in !person.samples.contains(where:{$0.session==s.session && $0.source==s.source && $0.epoch==s.epoch && $0.start<s.end && $0.end>s.start})}
        guard !additions.isEmpty else{return nil}
        // Retain existing references and append bounded independent examples.
        let all=person.samples+additions
        let combined=all.count<=12 ? all:Array(all.prefix(3))+Array(all.suffix(9))
        archive.people[index]=VoiceprintPerson(id:person.id,name:person.name,authorizedAt:person.authorizedAt,enabled:person.enabled,samples:combined)
    } else {
        guard archive.people.count<voiceprintMaximumPeople else{return nil}
        archive.people.append(VoiceprintPerson(id:UUID().uuidString,name:name,authorizedAt:ISO8601DateFormatter().string(from:now),enabled:true,samples:samples))
    }
    archive.revision+=1
    return try archive.validated(domain:domain)
}

// Schema 2 retains the original reference set and each explicit confirmation's
// contribution. `people` is a rebuildable matching view, never the undo owner.
struct VoiceprintLearningContribution:Codable,Equatable {
    let confirmationID:String
    let personID:String
    let name:String
    let sharedPerson:SharedPersonReference?
    let confirmedAt:String
    let samples:[VoiceprintSample]
    let automatic:VoiceprintAutomaticEvidence?
    var session:String {samples.first?.session ?? ""}
    init(confirmationID:String,personID:String,name:String,sharedPerson:SharedPersonReference?=nil,confirmedAt:String,samples:[VoiceprintSample],automatic:VoiceprintAutomaticEvidence?=nil) {
        self.confirmationID=confirmationID;self.personID=personID;self.name=name;self.sharedPerson=sharedPerson;self.confirmedAt=confirmedAt;self.samples=samples;self.automatic=automatic
    }
}
struct VoiceprintLearningLedger:Codable,Equatable {
    var baseline:[VoiceprintPerson]
    var contributions:[VoiceprintLearningContribution]
    var revokedConfirmationIDs:[String]
    var enabledOverrides:[String:Bool]
    // The name a person goes by, set by alignment or by hand. A contribution
    // keeps the name it was confirmed under, because the meeting's own record
    // is checked against it; those names are this person's other spellings.
    var personNames:[String:String]?=nil
}
enum VoiceprintLearningError:Error {
    case invalidConfirmation,conflictingIdentity,conflictingVoice,revokedConfirmation,capacity,disabled
}
let voiceprintMaximumPeople=64
// The list cache uses the same admission bound as load and save.
let voiceprintMaximumFileBytes=16_000_000
let voiceprintMaximumContributions=512
let voiceprintMaximumContributionSamples=2048
private let voiceprintMaximumRevocations=2048

struct VoiceprintLearningPolicy {
    static let preferenceKey="VoiceprintContinuousLearningEnabled"
    private static let gate=NSRecursiveLock()
    private let defaults:UserDefaults
    init(defaults:UserDefaults = .standard) {self.defaults=defaults}
    var isEnabled:Bool {defaults.object(forKey:Self.preferenceKey) as? Bool ?? false}
    func setEnabled(_ enabled:Bool) {Self.gate.lock();defer{Self.gate.unlock()};defaults.set(enabled,forKey:Self.preferenceKey)}
    // 0.4.10 moved the app to one bundle identity; the voiceprints moved with the shared data directory
    // but the learning choice stayed in the old app's preferences. Carry an explicit choice over once.
    static let legacyDomains=["com.joesang.meeting-assistant.desktop","com.joesang.meeting-assistant"]
    @discardableResult
    func adoptLegacyChoice(from legacy:[UserDefaults])->Bool {
        Self.gate.lock();defer{Self.gate.unlock()}
        guard defaults.object(forKey:Self.preferenceKey)==nil,
              let choice=legacy.lazy.compactMap({$0.object(forKey:Self.preferenceKey) as? Bool}).first else{return false}
        defaults.set(choice,forKey:Self.preferenceKey);return true
    }
    func commitIfEnabled(_ replace:()throws->Void)throws {
        Self.gate.lock();defer{Self.gate.unlock()}
        guard isEnabled else{throw Failure(code:"voice_learning_not_authorized")}
        try replace()
    }
}

func voiceSampleOverlap(_ a:VoiceprintSample,_ b:VoiceprintSample)->Bool {
    // Simultaneous copies on another source/epoch are still the same speech.
    a.session==b.session && a.start<b.end && a.end>b.start
}
func voiceSimilarity(_ a:VoiceprintSample,_ b:VoiceprintSample)->Double {
    // Bit-identical to zip/reduce: the same products added in the same order.
    voiceprintDot(a.vector,b.vector)
}
private func validSharedVoicePerson(_ value:SharedPersonReference?)->Bool {
    guard let value else{return true}
    return (try? value.validated()) != nil
}
private func validVoiceSamples(_ samples:[VoiceprintSample],minimum:Int,maximum:Int)->Bool {
    guard (minimum...maximum).contains(samples.count) else{return false}
    var intervals:[String:[VoiceprintSample]]=[:]
    for sample in samples {
        guard !sample.session.isEmpty,sample.session.count<=160,isTranscriptAudioTrack(sample.source),sample.source.count<=160,
              !sample.epoch.isEmpty,sample.epoch.count<=160,sample.start.isFinite,sample.end.isFinite,sample.start>=0,
              (1.9...4.01).contains(sample.end-sample.start),VoiceprintArchive.validVector(sample.vector),
              sample.context?.valid != false,sample.context == nil || sample.context?.channel==VoiceprintAcousticContext.channel(for:sample.source) else{return false}
        let key=sample.session+"\u{1f}"+sample.source+"\u{1f}"+sample.epoch
        guard !(intervals[key] ?? []).contains(where:{$0.start<sample.end && $0.end>sample.start}) else{return false}
        intervals[key,default:[]].append(sample)
    }
    return true
}
private func validVoicePerson(_ person:VoiceprintPerson)->Bool {
    UUID(uuidString:person.id) != nil && !person.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
        person.name.count<=80 && !person.name.unicodeScalars.contains(where:{$0.value<32}) &&
        ISO8601DateFormatter().date(from:person.authorizedAt) != nil && validSharedVoicePerson(person.sharedPerson) &&
        (person.sharedPerson == nil || person.sharedPerson?.name==person.name) &&
        validVoiceSamples(person.samples,minimum:3,maximum:12)
}
private func validVoiceContribution(_ value:VoiceprintLearningContribution)->Bool {
    guard UUID(uuidString:value.confirmationID) != nil,UUID(uuidString:value.personID) != nil,
          !value.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,value.name.count<=80,
          !value.name.unicodeScalars.contains(where:{$0.value<32}),validSharedVoicePerson(value.sharedPerson),
          value.sharedPerson == nil || value.sharedPerson?.name==value.name,
          ISO8601DateFormatter().date(from:value.confirmedAt) != nil,
          validVoiceSamples(value.samples,minimum:value.automatic == nil ? 1:3,maximum:8),
          value.samples.allSatisfy({$0.session==value.session}) else{return false}
    if let automatic=value.automatic {return validAutomaticVoiceEvidence(automatic,samples:value.samples)}
    for i in value.samples.indices {for j in value.samples.indices where j>i {
        if voiceSampleOverlap(value.samples[i],value.samples[j]) || voiceSimilarity(value.samples[i],value.samples[j])<0.60 {return false}
    }}
    return true
}
func uniqueVoiceSamples(_ values:[VoiceprintSample])->[VoiceprintSample] {
    var result:[VoiceprintSample]=[]
    for sample in values where !result.contains(where:{voiceSampleOverlap($0,sample)}) {result.append(sample)}
    return result
}
private func learnedVoiceSamples(_ values:[VoiceprintSample])->[VoiceprintSample] {
    let unique=uniqueVoiceSamples(values)
    return learnedVoiceIndices(count:unique.count){voiceSimilarity(unique[$0],unique[$1])>=0.60}.map{unique[$0]}
}
// Each acoustic condition needs three mutually consistent independent
// confirmations. A single edit is retained as pending evidence, not trained.
// Takes samples in order, none overlapping another; `similar` is symmetric.
// Returns the positions that belong to a group of three or more, in order.
func learnedVoiceIndices(count:Int,similar:(Int,Int)->Bool)->[Int] {
    var groups:[[Int]]=[]
    var group=[Int](repeating:0,count:count)
    for index in 0..<count {
        if let found=groups.firstIndex(where:{$0.allSatisfy{similar($0,index)}}) {groups[found].append(index);group[index]=found}
        else {group[index]=groups.count;groups.append([index])}
    }
    return (0..<count).filter{groups[group[$0]].count>=3}
}
// Preserve the first three references and reserve a complete three-sample
// cohort for each recent recording condition before spending spare slots on
// recency. The reversible ledger still owns every original and contribution.
private func contextBalancedVoiceSamples(_ all:[VoiceprintSample])->[VoiceprintSample] {
    guard all.count>12 else{return all}
    guard all.contains(where:{$0.context != nil}) else{return Array(all.prefix(3))+Array(all.suffix(9))}
    var selected=Set(Array(all.indices.prefix(3)))
    var contexts:[VoiceprintAcousticContext?]=[]
    for sample in all.reversed() where !contexts.contains(sample.context) {contexts.append(sample.context)}
    for context in contexts {
        let cohort=all.indices.filter{all[$0].context==context}
        guard cohort.count>=3 else{continue}
        let existing=cohort.filter{selected.contains($0)}.count
        let needed=max(0,3-existing)
        let missing=cohort.reversed().filter{!selected.contains($0)}.prefix(needed)
        guard selected.count+missing.count<=12 else{continue}
        selected.formUnion(missing)
    }
    for index in all.indices.reversed() where selected.count<12 {selected.insert(index)}
    return all.indices.filter{selected.contains($0)}.map{all[$0]}
}
private func projectVoiceLedger(_ ledger:VoiceprintLearningLedger)throws->[VoiceprintPerson] {
    let active=ledger.contributions.filter{$0.automatic==nil && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}
    let ids=Array(ledger.baseline.map(\.id)+active.map(\.personID)).reduce(into:[String]()){if !$0.contains($1){$0.append($1)}}
    guard ids.count<=voiceprintMaximumPeople else{throw VoiceprintLearningError.capacity}
    var result:[VoiceprintPerson]=[]
    for id in ids {
        let baseline=ledger.baseline.first{$0.id==id}
        let additions=active.filter{$0.personID==id}
        let references=([baseline?.sharedPerson]+additions.map(\.sharedPerson)).compactMap{$0}
        guard Set(references.map(\.id)).count<=1,Set(references.map(\.name)).count<=1 else{throw VoiceprintLearningError.conflictingIdentity}
        guard let first=additions.first else {
            if var baseline {
                if let enabled=ledger.enabledOverrides[id] {baseline.enabled=enabled}
                if let name=ledger.personNames?[id] {baseline=VoiceprintPerson(id:id,name:name,authorizedAt:baseline.authorizedAt,enabled:baseline.enabled,samples:baseline.samples,sharedPerson:baseline.sharedPerson?.name==name ? baseline.sharedPerson:nil)}
                result.append(baseline)
            }
            continue
        }
        let shared=references.last
        let name=ledger.personNames?[id] ?? shared?.name ?? baseline?.name ?? first.name
        let eligible=learnedVoiceSamples(additions.flatMap(\.samples))
        // Baseline order and sample bytes are preserved. Trimming applies only
        // to this view; undo rebuilds from the complete original and ledger.
        let original=baseline?.samples ?? []
        let all=original+uniqueVoiceSamples(eligible).filter{sample in !original.contains(where:{voiceSampleOverlap($0,sample)})}
        guard all.count>=3 else{continue}
        let samples=contextBalancedVoiceSamples(all)
        result.append(VoiceprintPerson(id:id,name:name,authorizedAt:baseline?.authorizedAt ?? first.confirmedAt,
            enabled:ledger.enabledOverrides[id] ?? baseline?.enabled ?? true,samples:samples,sharedPerson:shared?.name==name ? shared:nil))
    }
    let sharedIDs=result.compactMap{$0.sharedPerson?.id}
    guard Set(sharedIDs).count==sharedIDs.count else{throw VoiceprintLearningError.conflictingIdentity}
    return result
}
private func voiceLedger(_ archive:VoiceprintArchive?)->VoiceprintLearningLedger {
    archive?.learning ?? VoiceprintLearningLedger(baseline:archive?.people ?? [],contributions:[],revokedConfirmationIDs:[],enabledOverrides:[:])
}
func archiveWithVoiceLedger(_ old:VoiceprintArchive?,ledger:VoiceprintLearningLedger,domain:String)throws->VoiceprintArchive {
    var archive=VoiceprintArchive(schema:2,partition:SpeakerEmbeddingBackend.partition,inputKind:domain,
        revision:(old?.revision ?? 0)+1,people:try projectVoiceLedger(ledger))
    archive.learning=ledger
    let validated=try archive.validated(domain:domain)
    guard try JSONEncoder().encode(validated).count<=voiceprintMaximumFileBytes else{throw VoiceprintLearningError.capacity}
    return validated
}

func archiveAddingVoiceConfirmation(_ old:VoiceprintArchive?,contribution:VoiceprintLearningContribution,domain:String)throws->VoiceprintArchive {
    if let old {_ = try old.validated(domain:domain)}
    guard contribution.automatic==nil,validVoiceContribution(contribution) else{throw VoiceprintLearningError.invalidConfirmation}
    var ledger=voiceLedger(old)
    guard !ledger.revokedConfirmationIDs.contains(contribution.confirmationID) else{throw VoiceprintLearningError.revokedConfirmation}
    guard ledger.enabledOverrides[contribution.personID] != false,
          ledger.baseline.first(where:{$0.id==contribution.personID})?.enabled != false || ledger.enabledOverrides[contribution.personID]==true else{throw VoiceprintLearningError.disabled}
    let knownReferences=([ledger.baseline.first{$0.id==contribution.personID}?.sharedPerson]+ledger.contributions.filter{$0.personID==contribution.personID && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}.map(\.sharedPerson)).compactMap{$0}
    if let shared=contribution.sharedPerson {
        guard knownReferences.allSatisfy({$0.id==shared.id && $0.name==shared.name}),
              !ledger.baseline.contains(where:{$0.id != contribution.personID && $0.sharedPerson?.id==shared.id}),
              !ledger.contributions.contains(where:{$0.personID != contribution.personID && $0.sharedPerson?.id==shared.id && !ledger.revokedConfirmationIDs.contains($0.confirmationID)}) else{throw VoiceprintLearningError.conflictingIdentity}
    }
    let references=old.map{VoiceprintReferenceTable(archive:$0,excludingSession:nil,includingAutomatic:false)}
    for sample in contribution.samples {
        let scores=references?.scores(sample.vector) ?? []
        if let best=scores.first,best.0 != contribution.personID,best.1>=0.60,best.1-(scores.dropFirst().first?.1 ?? 0)>=0.14 {throw VoiceprintLearningError.conflictingVoice}
    }
    if let index=ledger.contributions.firstIndex(where:{$0.confirmationID==contribution.confirmationID}) {
        let previous=ledger.contributions[index]
        guard previous.automatic==nil,previous.personID==contribution.personID,previous.name==contribution.name,
              previous.sharedPerson==contribution.sharedPerson,previous.confirmedAt==contribution.confirmedAt,
              previous.session==contribution.session else{throw VoiceprintLearningError.conflictingIdentity}
        var merged=previous.samples
        for sample in contribution.samples {
            if merged.contains(sample) {continue}
            guard !merged.contains(where:{voiceSampleOverlap($0,sample)}) else{throw VoiceprintLearningError.invalidConfirmation}
            merged.append(sample)
        }
        if merged==previous.samples {return old!}
        guard merged.count<=8 else{throw VoiceprintLearningError.capacity}
        let next=VoiceprintLearningContribution(confirmationID:previous.confirmationID,personID:previous.personID,name:previous.name,
            sharedPerson:previous.sharedPerson,confirmedAt:previous.confirmedAt,samples:merged)
        guard validVoiceContribution(next) else{throw VoiceprintLearningError.conflictingVoice}
        ledger.contributions[index]=next
    } else {
        guard ledger.contributions.count<voiceprintMaximumContributions else{throw VoiceprintLearningError.capacity}
        ledger.contributions.append(contribution)
    }
    guard ledger.contributions.reduce(0,{$0+$1.samples.count})<=voiceprintMaximumContributionSamples else{throw VoiceprintLearningError.capacity}
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}
func archiveRevokingVoiceConfirmation(_ old:VoiceprintArchive,confirmationID:String,domain:String)throws->VoiceprintArchive {
    _ = try old.validated(domain:domain)
    guard UUID(uuidString:confirmationID) != nil else{throw VoiceprintLearningError.invalidConfirmation}
    var ledger=voiceLedger(old)
    if ledger.revokedConfirmationIDs.contains(confirmationID) {return old}
    guard ledger.revokedConfirmationIDs.count<voiceprintMaximumRevocations else{throw VoiceprintLearningError.capacity}
    // Keep a small durable tombstone, including for a cancelled write which has
    // not landed yet. Delayed callbacks cannot silently relearn a revoked edit.
    ledger.revokedConfirmationIDs.append(confirmationID)
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}
extension VoiceprintArchive {
    // Everyone the ledger knows, including people still collecting their first
    // three samples, with the other spellings they were confirmed under.
    var knownPeople:[(id:String,name:String,aliases:[String])] {
        let ledger=learning,active=(ledger?.contributions ?? []).filter{!(ledger?.revokedConfirmationIDs.contains($0.confirmationID) ?? false)}
        var ids:[String]=[]
        for id in (ledger?.baseline.map(\.id) ?? people.map(\.id))+active.map(\.personID) where !ids.contains(id) {ids.append(id)}
        return ids.compactMap { id in
            let own=active.filter{$0.personID==id}
            guard let name=ledger?.personNames?[id] ?? people.first(where:{$0.id==id})?.name ?? ledger?.baseline.first(where:{$0.id==id})?.name ?? own.first?.name else{return nil}
            var aliases:[String]=[]
            for other in own.map(\.name) where other != name && !aliases.contains(other) {aliases.append(other)}
            return (id,name,aliases)
        }
    }
}
func archiveRenamingVoicePerson(_ old:VoiceprintArchive,personID:String,name raw:String,domain:String)throws->VoiceprintArchive {
    _ = try old.validated(domain:domain)
    let name=raw.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !name.isEmpty,name.count<=80,!name.unicodeScalars.contains(where:{$0.value<32}),old.knownPeople.contains(where:{$0.id==personID}) else{throw VoiceprintLearningError.invalidConfirmation}
    if let same=old.knownPeople.first(where:{$0.id != personID && $0.name==name}) {return try archiveMergingVoicePeople(old,from:personID,into:same.id,domain:domain)}
    var ledger=voiceLedger(old),names=ledger.personNames ?? [:]
    guard names[personID] != name else{return old}
    names[personID]=name;ledger.personNames=names
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}
// Every sample stays and keeps the name it was confirmed under; only who it
// belongs to changes. A person heard on both microphone and computer audio is
// exactly what matching needs. Staying off is kept if either side was off.
func archiveMergingVoicePeople(_ old:VoiceprintArchive,from requestedSource:String,into requestedTarget:String,domain:String)throws->VoiceprintArchive {
    _ = try old.validated(domain:domain)
    let known=old.knownPeople
    guard requestedSource != requestedTarget,known.contains(where:{$0.id==requestedSource}),let name=known.first(where:{$0.id==requestedTarget})?.name else{throw VoiceprintLearningError.invalidConfirmation}
    var ledger=voiceLedger(old),source=requestedSource,target=requestedTarget
    // Original references cannot move, so the baseline person keeps its identity.
    let sourceIsBaseline=ledger.baseline.contains{$0.id==source}
    if sourceIsBaseline {
        guard !ledger.baseline.contains(where:{$0.id==target}) else{throw VoiceprintLearningError.conflictingIdentity}
        swap(&source,&target)
    }
    let disabled=[source,target].contains{id in ledger.enabledOverrides[id]==false || (ledger.enabledOverrides[id]==nil && ledger.baseline.first{$0.id==id}?.enabled==false)}
    var revoked=ledger.revokedConfirmationIDs
    ledger.contributions=ledger.contributions.map { row in
        guard row.personID==source else{return row}
        var id=row.confirmationID
        if let automatic=row.automatic {
            id=automaticContributionID(personID:target,key:automatic.key,support:automatic.support)
            if let index=revoked.firstIndex(of:row.confirmationID) {revoked[index]=id}
        }
        return VoiceprintLearningContribution(confirmationID:id,personID:target,name:row.name,sharedPerson:row.sharedPerson,confirmedAt:row.confirmedAt,samples:row.samples,automatic:row.automatic)
    }
    ledger.revokedConfirmationIDs=revoked
    ledger.enabledOverrides.removeValue(forKey:source)
    if disabled {ledger.enabledOverrides[target]=false}
    var names=ledger.personNames ?? [:]
    names.removeValue(forKey:source);names[target]=name;ledger.personNames=names
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}
// Follow the authoritative spelling. Someone already known under it absorbs the
// other spellings; nobody is merged on a guess, because `resolved` holds only
// names with exactly one authoritative owner.
func archiveAligningVoiceNames(_ old:VoiceprintArchive,resolved:[String:String],domain:String)throws->VoiceprintArchive {
    var archive=old
    for _ in 0..<voiceprintMaximumPeople*2 {
        guard let person=archive.knownPeople.first(where:{person in resolved[person.name].map{$0 != person.name} ?? false}),
              let canonical=resolved[person.name] else{break}
        let next=try archiveRenamingVoicePerson(archive,personID:person.id,name:canonical,domain:domain)
        guard next.revision != archive.revision else{break}
        archive=next
    }
    return archive
}
func archiveSettingVoiceEnabled(_ old:VoiceprintArchive,personID:String,enabled:Bool,domain:String)throws->VoiceprintArchive {
    _ = try old.validated(domain:domain)
    var ledger=voiceLedger(old)
    guard ledger.baseline.contains(where:{$0.id==personID}) || ledger.contributions.contains(where:{$0.personID==personID}) || ledger.enabledOverrides[personID] != nil else{throw VoiceprintLearningError.conflictingIdentity}
    if ledger.enabledOverrides[personID]==enabled {return old}
    guard ledger.enabledOverrides.count<128 || ledger.enabledOverrides[personID] != nil else{throw VoiceprintLearningError.capacity}
    ledger.enabledOverrides[personID]=enabled
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}

// This is an explicit durable user-state reconciliation, never a model callback.
// Re-enabling an old confirmation is permitted only through this entry point.
func archiveReconcilingVoiceConfirmations(_ old:VoiceprintArchive,session:String,activeIDs:Set<String>,domain:String)throws->VoiceprintArchive {
    _ = try old.validated(domain:domain)
    guard !session.isEmpty,session.count<=160,activeIDs.count<=4096,activeIDs.allSatisfy({UUID(uuidString:$0) != nil}) else{throw VoiceprintLearningError.invalidConfirmation}
    var ledger=voiceLedger(old)
    var revoked=Set(ledger.revokedConfirmationIDs)
    for contribution in ledger.contributions where contribution.automatic==nil && contribution.session==session {
        if activeIDs.contains(contribution.confirmationID) {revoked.remove(contribution.confirmationID)}
        else {revoked.insert(contribution.confirmationID)}
    }
    guard revoked.count<=voiceprintMaximumRevocations else{throw VoiceprintLearningError.capacity}
    if revoked==Set(ledger.revokedConfirmationIDs) {return old}
    ledger.revokedConfirmationIDs=revoked.sorted()
    return try archiveWithVoiceLedger(old,ledger:ledger,domain:domain)
}
