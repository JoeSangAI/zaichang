import Foundation
import CryptoKit

/// Lossless chunk storage: sealed chunks become FLAC only after a byte-exact
/// round trip, every reader gets the original PCM back, and crash recovery,
/// archive and restore keep working on compressed sessions.
func meetingAudioChunkChecks(base:URL)throws->[String] {
    let fm=FileManager.default
    try fm.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    func digest(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
    func folder()throws->URL {let url=base.appendingPathComponent(UUID().uuidString,isDirectory:true);try fm.createDirectory(at:url,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);return url}
    func chunk(_ directory:URL,_ track:String,_ index:Int,_ ext:String)->URL {directory.appendingPathComponent(track+String(format:"-%06d.",index)+ext)}
    func manifest(_ directory:URL,_ track:String)throws->[String:Any] {try JSONSerialization.jsonObject(with:Data(contentsOf:directory.appendingPathComponent(track+"-manifest.json"))) as! [String:Any]}
    func expect(_ condition:Bool,_ code:String)throws {guard condition else{throw Failure(code:code)}}
    func expectFailure(_ operation:()throws->Void)throws->String {
        do {try operation()} catch let failure as Failure {return failure.code}
        throw Failure(code:"flac_check_expected_failure")
    }
    // Deterministic voice-like signal: two drifting tones, an envelope and noise.
    func signal(_ bytes:Int,seed:UInt32)->Data {
        var state=seed,out=Data(capacity:bytes)
        for n in 0..<(bytes/2) {
            state=state &* 1664525 &+ 1013904223
            let t=Double(n)/16000,env=0.5+0.5*sin(2*Double.pi*1.7*t)
            let value=env*(6000*sin(2*Double.pi*(180+40*sin(t))*t)+2500*sin(2*Double.pi*910*t))+Double(Int32(bitPattern:state)>>20)
            var sample=Int16(max(-32768,min(32767,value.rounded()))).littleEndian
            withUnsafeBytes(of:&sample){out.append(contentsOf:$0)}
        }
        return out
    }
    func record(_ directory:URL,_ track:String,_ audio:Data,compress:Bool=true,finish:Bool=true)throws->RecordingJournal {
        let journal=try RecordingJournal(directory:directory,track:track,freeSpace:{1_000_000_000})
        journal.compressesSealedChunks=compress
        for offset in stride(from:0,to:audio.count,by:3200) {try journal.enqueue(Data(audio[offset..<min(audio.count,offset+3200)]),at:1000+Double(offset)/32000)}
        if finish {journal.finish()}
        journal.wait();journal.waitForCompression()
        return journal
    }
    var checks:[String]=[]

    // 1. The writer compresses sealed full chunks; the open tail stays PCM.
    let live=try folder(),audio=signal(800_000,seed:7)
    let writer=try record(live,"mic",audio)
    let sealed=try manifest(live,"mic")
    let entries=sealed["chunks"] as! [[String:Any]]
    try expect(entries.count==3 && entries.map{$0["bytes"] as? Int}==[320_000,320_000,160_000],"flac_check_manifest_shape")
    for index in 0..<3 {
        let part=Data(audio[index*320_000..<min(audio.count,(index+1)*320_000)])
        try expect(entries[index]["sha256"] as? String==digest(part),"flac_check_manifest_digest_changed")
        try expect(MeetingAudioChunkFile.read(chunk(live,"mic",index,"pcm"))==part,"flac_check_roundtrip_bytes")
        try expect(MeetingAudioChunkFile.byteCount(chunk(live,"mic",index,"pcm"))==part.count,"flac_check_streaminfo_bytes")
    }
    try expect(fm.fileExists(atPath:chunk(live,"mic",0,"flac").path) && !fm.fileExists(atPath:chunk(live,"mic",0,"pcm").path) &&
               fm.fileExists(atPath:chunk(live,"mic",1,"flac").path) && fm.fileExists(atPath:chunk(live,"mic",2,"pcm").path) &&
               !fm.fileExists(atPath:chunk(live,"mic",2,"flac").path),"flac_check_sealed_chunks_not_compressed")
    var flacBytes=0
    for index in 0..<2 {flacBytes+=try chunk(live,"mic",index,"flac").resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0}
    try expect(flacBytes<640_000,"flac_check_not_smaller")
    checks += ["writer_compresses_sealed_chunks_after_sealing","open_tail_chunk_stays_pcm","manifest_digests_describe_original_pcm","flac_decodes_byte_exact"]
    var replay=Data(),cursor=0
    while let (packet,_)=try writer.read(cursor) {replay.append(packet);cursor+=packet.count}
    try expect(replay==audio,"flac_check_journal_replay")
    let reopened=try RecordingJournal(directory:live,track:"mic")
    try expect(reopened.bytes()==audio.count && reopened.fault()==nil,"flac_check_reopen_failed")
    try expect(!sessionCacheMayNeedRecovery(at:live),"flac_check_cheap_gate_false_positive")
    let range=try MeetingAudioChunkFile.read(chunk(live,"mic",1,"pcm"),offset:1_000,count:3_200)
    try expect(range==audio[321_000..<324_200],"flac_check_range_read")
    checks += ["journal_replay_reads_compressed_chunks","reopened_journal_verifies_flac_digests","library_gate_reads_flac_streaminfo"]

    // 2. Crash recovery: an unsealed PCM tail after compressed chunks is adopted.
    let crashed=try folder(),crashAudio=signal(700_000,seed:11)
    let unfinished=try record(crashed,"mic-raw",crashAudio,finish:false);_ = unfinished
    try expect(fm.fileExists(atPath:chunk(crashed,"mic-raw",1,"flac").path),"flac_check_crash_fixture")
    // Replay the checkpoint published just after opening the raw microphone tail.
    let journal=try manifest(crashed,"mic-raw")
    let head=Array((journal["chunks"] as! [[String:Any]]).prefix(2))
    let boundary=head.reduce(0){$0+($1["bytes"] as! Int)}
    let marker:[String:Any]=["index":head.count,"start_sample":boundary/2,"bytes":0]
    var checkpoint=journal
    checkpoint["chunks"]=head+[marker];checkpoint["written_bytes"]=boundary
    let reader=MeetingAcousticRefinement.Audio(crashed,1000,true)
    reader.manifests["mic-raw"]=checkpoint
    try expect(try reader.window("mic-raw",9,12).count==48_000,"live_voice_empty_tail_blocks_prior_audio")
    try expect(try expectFailure{_=try reader.window("mic-raw",19,21)}=="acoustic_window_missing","live_voice_reads_beyond_checkpoint")
    checkpoint["ended"]=true;reader.manifests["mic-raw"]=checkpoint
    try expect(try expectFailure{_=try reader.window("mic-raw",9,12)}=="acoustic_audio_invalid","sealed_voice_accepted_empty_tail")
    checks.append("live_voice_reads_sealed_prefix_during_chunk_rollover")
    let tail=Data(repeating:3,count:4_800)
    let handle=try FileHandle(forWritingTo:chunk(crashed,"mic-raw",2,"pcm"));try handle.seekToEnd();try handle.write(contentsOf:tail);try handle.close()
    let recovered=try recoverInterruptedSessionCache(at:crashed)
    let afterCrash=try manifest(crashed,"mic-raw")
    try expect(recovered.state=="recovered_unclean_shutdown" && afterCrash["written_bytes"] as? Int==crashAudio.count+tail.count &&
               afterCrash["error"] as? String=="cache_unclean_shutdown","flac_check_cache_recovery")
    try expect(MeetingAudioChunkFile.read(chunk(crashed,"mic-raw",0,"pcm"))==crashAudio[0..<320_000],"flac_check_recovery_changed_audio")
    let rerun=try recoverInterruptedSessionCache(at:crashed)
    try expect(rerun.state=="unchanged","flac_check_recovery_not_idempotent")
    checks += ["cache_recovery_verifies_flac_chunks","cache_recovery_adopts_pcm_tail_after_flac"]

    // 3. A damaged FLAC is refused, never silently accepted.
    let damaged=try folder();_ = try record(damaged,"mic",signal(640_000,seed:13))
    var bytes=try Data(contentsOf:chunk(damaged,"mic",0,"flac"));bytes[bytes.count/2]^=0x5A
    try bytes.write(to:chunk(damaged,"mic",0,"flac"))
    let damageCode=try expectFailure{_ = try RecordingJournal(directory:damaged,track:"mic")}
    try expect(["cache_audio_integrity","audio_chunk_flac_decode","cache_audio_truncated"].contains(damageCode),"flac_check_damage_code_"+damageCode)
    checks += ["damaged_flac_is_refused"]

    // 4. Compression refuses a digest mismatch and leaves the PCM alone.
    let refused=try folder(),plain=signal(320_000,seed:17)
    try plain.write(to:chunk(refused,"mic",0,"pcm"))
    let mismatch=try expectFailure{try MeetingAudioChunkFile.compress(chunk(refused,"mic",0,"pcm"),expectedBytes:plain.count,expectedSHA256:String(repeating:"0",count:64))}
    let untouched=try Data(contentsOf:chunk(refused,"mic",0,"pcm"))
    try expect(mismatch=="audio_chunk_compress_source_mismatch" && untouched==plain &&
               !fm.fileExists(atPath:chunk(refused,"mic",0,"flac").path),"flac_check_mismatch_touched_pcm")
    // 5. Interrupted between writing FLAC and removing PCM: the next run finishes.
    try MeetingAudioChunkFile.encodeFLAC(plain,to:chunk(refused,"mic",0,"flac"))
    try Data("partial".utf8).write(to:refused.appendingPathComponent(".mic-000000.flac.tmp-"+UUID().uuidString))
    try expect(MeetingAudioChunkFile.storedURL(chunk(refused,"mic",0,"pcm"))?.pathExtension=="pcm","flac_check_pcm_not_preferred")
    let finished=try MeetingAudioChunkFile.compress(chunk(refused,"mic",0,"pcm"),expectedBytes:plain.count,expectedSHA256:digest(plain))
    MeetingAudioChunkFile.removeStaleTemporaries(in:refused)
    let finishedBytes=try MeetingAudioChunkFile.read(chunk(refused,"mic",0,"pcm"))
    let leftovers=try fm.contentsOfDirectory(atPath:refused.path).filter{$0.contains(".tmp-")}
    try expect(finished.0 == .compressed && !fm.fileExists(atPath:chunk(refused,"mic",0,"pcm").path) &&
               finishedBytes==plain && leftovers.isEmpty,"flac_check_interrupted_compression")
    checks += ["digest_mismatch_keeps_pcm","interrupted_compression_completes_without_overwrite"]

    // 6. An old PCM-only meeting migrates under its writer lock, idempotently.
    let old=try folder(),oldAudio=signal(960_000,seed:19)
    _ = try record(old,"mic",oldAudio,compress:false)
    _ = try record(old,"remote",signal(400_000,seed:23),compress:false)
    let oldNames=try fm.contentsOfDirectory(atPath:old.path)
    try expect(oldNames.filter{$0.hasSuffix(".flac")}.isEmpty,"flac_check_old_fixture")
    let lease=try SessionCacheWriterLease.acquire(directory:old)
    let lockCode=try expectFailure{_ = try compressSessionAudio(at:old)}
    try expect(lockCode=="cache_writer_active","flac_check_lock_ignored")
    lease.release()
    let migrated=try compressSessionAudio(at:old)
    try expect(migrated["compressed"] as? Int==4 && (migrated["failures"] as? [Any])?.isEmpty==true &&
               (migrated["stored_bytes_after"] as? Int ?? .max)<(migrated["stored_bytes_before"] as? Int ?? 0),"flac_check_migration_counts")
    let again=try compressSessionAudio(at:old)
    try expect(again["compressed"] as? Int==0 && again["already_compressed"] as? Int==4,"flac_check_migration_not_idempotent")
    let oldJournal=try RecordingJournal(directory:old,track:"mic")
    var oldReplay=Data();cursor=0
    while let (packet,_)=try oldJournal.read(cursor) {oldReplay.append(packet);cursor+=packet.count}
    try expect(oldReplay==oldAudio,"flac_check_migrated_replay")
    checks += ["migration_respects_writer_lock","old_meeting_migrates_losslessly","migration_is_idempotent"]

    // 7. Archive moves FLAC chunks into retirement and restore brings them back.
    let archived=try folder(),archivedAudio=signal(700_000,seed:29)
    let archive=try record(archived,"mic",archivedAudio)
    archive.commitAfterTranscript(archivedAudio.count);archive.wait()
    try "已归档文字".write(to:archived.appendingPathComponent("archived-transcript.txt"),atomically:true,encoding:.utf8)
    let retiredOK=try archiveAndCleanSessionAt(archived,text:"已归档文字")
    try expect(retiredOK,"flac_check_archive_refused")
    let leftChunks=try fm.contentsOfDirectory(atPath:archived.path).filter{$0.range(of:MeetingAudioChunkFile.suffixPattern,options:.regularExpression) != nil}
    try expect(leftChunks.isEmpty,"flac_check_archive_left_chunks")
    try restoreRetiredAudioAt(archived,sessionBase:base,allowedRetiredBase:base.appendingPathComponent(".retired"))
    var restored=Data()
    for index in 0..<3 {restored.append(try MeetingAudioChunkFile.read(chunk(archived,"mic",index,"pcm")))}
    try expect(restored==archivedAudio && fm.fileExists(atPath:chunk(archived,"mic",0,"flac").path),"flac_check_restore")
    checks += ["archive_retires_flac_chunks","restore_returns_flac_chunks_verified"]
    return checks
}
