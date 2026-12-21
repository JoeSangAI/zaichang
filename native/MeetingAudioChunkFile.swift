import Foundation
import AudioToolbox
import CryptoKit
import Darwin

/// Sealed recording chunks are stored as lossless FLAC once their bytes are
/// final. Every reader still names a chunk by its `.pcm` file; this resolves
/// whichever file is on disk and always returns the original PCM bytes, so
/// manifest sizes, start samples and SHA-256 digests stay those of the PCM.
///
/// A chunk is replaced only after its FLAC decodes back to exactly the same
/// bytes as the PCM and the manifest digest. Recording itself always writes
/// PCM; compression runs afterwards on its own low-priority queue.
enum MeetingAudioChunkFile {
    static let sealedBytes=320000
    static let sampleRate=16000

    /// RecordingJournal publishes the new file before writing its first packet.
    /// On the raw mic track that checkpoint can last the whole ten seconds.
    /// The marker covers no audio. Keep every other entry for normal validation.
    static func voiceChunks(_ chunks:[[String:Any]],manifest:[String:Any],written:Int,live:Bool)->ArraySlice<[String:Any]> {
        guard live,manifest["ended"] as? Bool==false,written>0,written%2==0,
              let tail=chunks.last,tail["index"] as? Int==chunks.count-1,
              tail["bytes"] as? Int==0,tail["start_sample"] as? Int==written/2,
              tail["sha256"]==nil else{return chunks[...]}
        return chunks.dropLast()
    }

    /// Matches both stored forms of a chunk name, e.g. `mic-000012.pcm` or `mic-000012.flac`.
    static let suffixPattern="-[0-9]{6}\\.(?:pcm|flac)$"

    static func flacURL(_ pcm:URL)->URL {pcm.deletingPathExtension().appendingPathExtension("flac")}
    static func pcmURL(_ url:URL)->URL {url.pathExtension=="flac" ? url.deletingPathExtension().appendingPathExtension("pcm"):url}
    /// The logical `.pcm` name for a stored chunk file name, or nil when it is not a chunk name.
    static func logicalName(_ name:String)->String? {
        if name.hasSuffix(".pcm") {return name}
        if name.hasSuffix(".flac") {return String(name.dropLast(5))+".pcm"}
        return nil
    }

    static func regularFile(_ url:URL)->Bool {
        var info=stat()
        guard lstat(url.path,&info)==0 else{return false}
        return (info.st_mode & S_IFMT)==S_IFREG
    }
    private static func missing(_ url:URL)->Bool {var info=stat();return lstat(url.path,&info) != 0 && errno==ENOENT}
    /// The stored file for a logical `.pcm` chunk name. PCM wins while both exist.
    static func storedURL(_ pcm:URL)->URL? {
        let pcm=pcmURL(pcm)
        if regularFile(pcm) {return pcm}
        let flac=flacURL(pcm)
        return regularFile(flac) ? flac:nil
    }
    static func exists(_ pcm:URL)->Bool {storedURL(pcm) != nil}
    static func isCompressed(_ pcm:URL)->Bool {storedURL(pcm)?.pathExtension=="flac"}
    /// Both names that may hold a chunk; used to move or protect every form of it.
    static func storedURLs(_ pcm:URL)->[URL] {let pcm=pcmURL(pcm);return [pcm,flacURL(pcm)].filter{regularFile($0)}}

    /// Decoded PCM length without decoding: the PCM file size, or the FLAC
    /// STREAMINFO sample count (checked to be 16 kHz, mono, 16-bit).
    static func byteCount(_ pcm:URL)throws->Int {
        guard let stored=storedURL(pcm) else{throw Failure(code:"audio_chunk_missing")}
        if stored.pathExtension=="pcm" {
            let attrs=try stored.resourceValues(forKeys:[.fileSizeKey]);return attrs.fileSize ?? 0
        }
        return try flacStreamInfoBytes(stored)
    }
    static func flacStreamInfoBytes(_ url:URL)throws->Int {
        let handle=try FileHandle(forReadingFrom:url);defer{try? handle.close()}
        guard let head=try handle.read(upToCount:42),head.count==42 else{throw Failure(code:"audio_chunk_flac_invalid")}
        let b=[UInt8](head)
        // "fLaC", then a STREAMINFO block (type 0) of 34 bytes.
        guard b[0]==0x66,b[1]==0x4C,b[2]==0x61,b[3]==0x43,b[4]&0x7F==0,b[5]==0,b[6]==0,b[7]==34 else{throw Failure(code:"audio_chunk_flac_invalid")}
        let s=Array(b[8..<42])
        let rate=(Int(s[10])<<12)|(Int(s[11])<<4)|(Int(s[12])>>4)
        let channels=((Int(s[12])>>1)&0x07)+1
        let bits=(((Int(s[12])&0x01)<<4)|(Int(s[13])>>4))+1
        let samples=((Int(s[13])&0x0F)<<32)|(Int(s[14])<<24)|(Int(s[15])<<16)|(Int(s[16])<<8)|Int(s[17])
        guard rate==sampleRate,channels==1,bits==16,samples>0 else{throw Failure(code:"audio_chunk_flac_invalid")}
        return samples*2
    }

    /// Whole chunk as PCM bytes. A reader that loses a race with compression
    /// (PCM removed after it was located) retries once with the FLAC file.
    static func read(_ pcm:URL,limit:Int=sealedBytes)throws->Data {
        let pcm=pcmURL(pcm)
        for _ in 0..<2 {
            guard let stored=storedURL(pcm) else{throw Failure(code:"audio_chunk_missing")}
            do {
                if stored.pathExtension=="pcm" {
                    let data=try Data(contentsOf:stored,options:.mappedIfSafe)
                    guard data.count<=limit else{throw Failure(code:"audio_chunk_too_large")}
                    return data
                }
                return try decodeFLAC(stored,limit:limit)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {continue}
            catch let error as Failure where error.code=="audio_chunk_flac_open" && missing(stored) {continue}
        }
        throw Failure(code:"audio_chunk_missing")
    }
    /// Whole chunk, refusing links and non-regular files like the readers did for PCM.
    static func readChecked(_ pcm:URL,limit:Int=sealedBytes,code:String="audio_chunk_invalid")throws->Data {
        guard let stored=storedURL(pcm) else{throw Failure(code:code)}
        let attrs=try stored.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard attrs.isRegularFile==true,attrs.isSymbolicLink != true else{throw Failure(code:code)}
        do {return try read(pcm,limit:limit)} catch {throw Failure(code:code)}
    }
    /// The first `bytes` of a chunk; an unsealed PCM tail may hold more on disk.
    static func readPrefix(_ pcm:URL,bytes:Int,code:String="audio_chunk_invalid")throws->Data {
        let data=try readChecked(pcm,code:code)
        guard data.count>=bytes else{throw Failure(code:code)}
        return data.count==bytes ? data:Data(data.prefix(bytes))
    }
    /// A byte range of a chunk; reads only that range of PCM, decodes FLAC whole.
    static func read(_ pcm:URL,offset:Int,count:Int)throws->Data {
        guard offset>=0,count>=0 else{throw Failure(code:"audio_chunk_range_invalid")}
        let pcm=pcmURL(pcm)
        if let stored=storedURL(pcm),stored.pathExtension=="pcm",let handle=try? FileHandle(forReadingFrom:stored) {
            defer{try? handle.close()}
            try handle.seek(toOffset:UInt64(offset));return try handle.read(upToCount:count) ?? Data()
        }
        let data=try read(pcm)
        guard offset<=data.count else{return Data()}
        return Data(data[data.startIndex+offset..<data.startIndex+min(data.count,offset+count)])
    }

    static func decodeFLAC(_ url:URL,limit:Int=sealedBytes)throws->Data {
        var file:ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL,&file)==noErr,let file else{throw Failure(code:"audio_chunk_flac_open")}
        defer{ExtAudioFileDispose(file)}
        var source=AudioStreamBasicDescription(),size=UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(file,kExtAudioFileProperty_FileDataFormat,&size,&source)==noErr,
              source.mFormatID==kAudioFormatFLAC,source.mSampleRate==Double(sampleRate),source.mChannelsPerFrame==1 else{throw Failure(code:"audio_chunk_flac_invalid")}
        var client=pcmFormat
        guard ExtAudioFileSetProperty(file,kExtAudioFileProperty_ClientDataFormat,UInt32(MemoryLayout<AudioStreamBasicDescription>.size),&client)==noErr else{throw Failure(code:"audio_chunk_flac_invalid")}
        var output=Data();let frames=4096
        var buffer=[Int16](repeating:0,count:frames)
        while true {
            var count=UInt32(frames)
            let status=buffer.withUnsafeMutableBytes{raw->OSStatus in
                var list=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:1,mDataByteSize:UInt32(raw.count),mData:raw.baseAddress))
                return ExtAudioFileRead(file,&count,&list)
            }
            guard status==noErr else{throw Failure(code:"audio_chunk_flac_decode")}
            if count==0 {break}
            buffer.withUnsafeBytes{output.append(contentsOf:$0.prefix(Int(count)*2))}
            guard output.count<=limit else{throw Failure(code:"audio_chunk_too_large")}
        }
        return output
    }
    private static var pcmFormat:AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate:Double(sampleRate),mFormatID:kAudioFormatLinearPCM,
            mFormatFlags:kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket:2,mFramesPerPacket:1,mBytesPerFrame:2,mChannelsPerFrame:1,mBitsPerChannel:16,mReserved:0)
    }
    static func encodeFLAC(_ pcm:Data,to url:URL)throws {
        guard !pcm.isEmpty,pcm.count%2==0 else{throw Failure(code:"audio_chunk_encode_invalid")}
        var flac=AudioStreamBasicDescription(mSampleRate:Double(sampleRate),mFormatID:kAudioFormatFLAC,
            mFormatFlags:kAppleLosslessFormatFlag_16BitSourceData,mBytesPerPacket:0,mFramesPerPacket:0,mBytesPerFrame:0,
            mChannelsPerFrame:1,mBitsPerChannel:0,mReserved:0)
        var file:ExtAudioFileRef?
        guard ExtAudioFileCreateWithURL(url as CFURL,kAudioFileFLACType,&flac,nil,AudioFileFlags.eraseFile.rawValue,&file)==noErr,let file else{throw Failure(code:"audio_chunk_encode_failed")}
        var disposed=false
        defer{if !disposed {ExtAudioFileDispose(file)}}
        var client=pcmFormat
        guard ExtAudioFileSetProperty(file,kExtAudioFileProperty_ClientDataFormat,UInt32(MemoryLayout<AudioStreamBasicDescription>.size),&client)==noErr else{throw Failure(code:"audio_chunk_encode_failed")}
        var bytes=[UInt8](pcm)
        let status=bytes.withUnsafeMutableBytes{raw->OSStatus in
            var list=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:1,mDataByteSize:UInt32(raw.count),mData:raw.baseAddress))
            return ExtAudioFileWrite(file,UInt32(raw.count/2),&list)
        }
        guard status==noErr else{throw Failure(code:"audio_chunk_encode_failed")}
        disposed=true
        guard ExtAudioFileDispose(file)==noErr else{throw Failure(code:"audio_chunk_encode_failed")}
    }

    enum Outcome:String {case compressed,alreadyCompressed="already_compressed",skipped}
    /// Replace one sealed chunk with FLAC after a byte-exact round trip. The
    /// caller owns the session's writer lease or is the writer itself. Any
    /// mismatch leaves the PCM untouched and throws.
    @discardableResult
    static func compress(_ pcm:URL,expectedBytes:Int,expectedSHA256:String)throws->(Outcome,Int) {
        let pcm=pcmURL(pcm),flac=flacURL(pcm),fm=FileManager.default
        guard expectedBytes>0,expectedBytes%2==0,expectedBytes<=sealedBytes,expectedSHA256.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil else{throw Failure(code:"audio_chunk_compress_unsealed")}
        func digest(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
        let pcmExists=regularFile(pcm),flacExists=regularFile(flac)
        if !pcmExists {
            guard flacExists else{throw Failure(code:"audio_chunk_missing")}
            return (.alreadyCompressed,0)
        }
        var info=stat();guard lstat(pcm.path,&info)==0 else{throw Failure(code:"audio_chunk_missing")}
        let original=try Data(contentsOf:pcm)
        guard original.count==expectedBytes,digest(original)==expectedSHA256 else{throw Failure(code:"audio_chunk_compress_source_mismatch")}
        // A crash between rename and unlink leaves both files: verify the FLAC
        // and finish removing the PCM, never overwrite an existing FLAC.
        if flacExists {
            guard try decodeFLAC(flac)==original,try flacStreamInfoBytes(flac)==original.count else{throw Failure(code:"audio_chunk_compress_conflict")}
        } else {
            let temporary=pcm.deletingLastPathComponent().appendingPathComponent("."+flac.lastPathComponent+".tmp-"+UUID().uuidString)
            defer{try? fm.removeItem(at:temporary)}
            try encodeFLAC(original,to:temporary)
            guard try decodeFLAC(temporary)==original,try flacStreamInfoBytes(temporary)==original.count else{throw Failure(code:"audio_chunk_compress_roundtrip_mismatch")}
            let handle=try FileHandle(forUpdating:temporary);try handle.synchronize();try handle.close()
            try fm.setAttributes([.posixPermissions:0o600,.modificationDate:Date(timeIntervalSince1970:Double(info.st_mtimespec.tv_sec)+Double(info.st_mtimespec.tv_nsec)/1e9)],ofItemAtPath:temporary.path)
            // link(2) refuses to replace an existing name, unlike rename(2).
            guard link(temporary.path,flac.path)==0 else{throw Failure(code:errno==EEXIST ? "audio_chunk_compress_conflict":"audio_chunk_compress_io")}
            // From here on, a failure removes the FLAC this call created and keeps the PCM.
            do {
                guard try decodeFLAC(flac)==original else{throw Failure(code:"audio_chunk_compress_roundtrip_mismatch")}
                guard (try? Data(contentsOf:pcm))==original else{throw Failure(code:"audio_chunk_compress_source_changed")}
            } catch {try? fm.removeItem(at:flac);throw error}
        }
        // The PCM must still be the bytes that were verified (moved or changed: keep it, stop).
        guard (try? Data(contentsOf:pcm))==original else{throw Failure(code:"audio_chunk_compress_source_changed")}
        let flacBytes=(try? flac.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
        try fm.removeItem(at:pcm)
        return (.compressed,original.count-flacBytes)
    }
    /// Remove FLAC temporaries left by an interrupted compression.
    static func removeStaleTemporaries(in directory:URL) {
        guard let names=try? FileManager.default.contentsOfDirectory(atPath:directory.path) else{return}
        for name in names where name.hasPrefix(".") && name.range(of:"-[0-9]{6}\\.flac\\.tmp-[0-9A-F-]{36}$",options:.regularExpression) != nil {
            try? FileManager.default.removeItem(at:directory.appendingPathComponent(name))
        }
    }

    /// Compress every sealed, full chunk of the given tracks. Partial tail
    /// chunks stay PCM because a resumed recording may still append to them.
    /// The caller must hold the session writer lease (or be its writer).
    static func compressSealedChunks(in directory:URL,tracks:[String],shouldContinue:()->Bool={true})->[String:Any] {
        removeStaleTemporaries(in:directory)
        var compressed=0,already=0,skipped=0,saved=0;var failures:[[String:Any]]=[]
        for track in tracks {
            guard shouldContinue() else{break}
            let manifestURL=directory.appendingPathComponent(track+"-manifest.json")
            guard let data=try? Data(contentsOf:manifestURL),let value=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
                  value["format"] as? String=="pcm_s16le",value["audio_cleaned"] as? Bool != true,
                  let chunks=value["chunks"] as? [[String:Any]] else{continue}
            for (index,chunk) in chunks.enumerated() {
                guard shouldContinue() else{break}
                guard chunk["index"] as? Int==index,let bytes=chunk["bytes"] as? Int,let hash=chunk["sha256"] as? String,
                      bytes==sealedBytes || (value["ended"] as? Bool==true && index<chunks.count-1 && bytes>0) else{skipped+=1;continue}
                let url=directory.appendingPathComponent(track+String(format:"-%06d.pcm",index))
                do {
                    let (outcome,gain)=try compress(url,expectedBytes:bytes,expectedSHA256:hash)
                    if outcome == .compressed {compressed+=1;saved+=gain} else {already+=1}
                } catch {
                    failures.append(["track":track,"index":index,"code":(error as? Failure)?.code ?? "audio_chunk_compress_failed"])
                }
            }
        }
        return ["compressed":compressed,"already_compressed":already,"skipped":skipped,"saved_bytes":saved,"failures":failures]
    }
}

/// Compress one stopped meeting's sealed chunks under its writer lock. A
/// meeting that is recording (lock held) or has a journal still open is left
/// alone; every chunk is replaced only after a byte-exact FLAC round trip.
func compressSessionAudio(at directory:URL)throws->[String:Any] {
    let lease=try SessionCacheWriterLease.acquire(directory:directory)
    defer {lease.release()}
    let tracks=try meetingAudioTracks(in:directory,transcriptOnly:false)
    func storedBytes()->Int {
        let names=(try? FileManager.default.contentsOfDirectory(atPath:directory.path)) ?? []
        return names.filter{$0.range(of:MeetingAudioChunkFile.suffixPattern,options:.regularExpression) != nil}.reduce(0){sum,name in
            sum+(((try? directory.appendingPathComponent(name).resourceValues(forKeys:[.fileSizeKey]))?.fileSize) ?? 0)}
    }
    var ready:[String]=[],open:[String]=[]
    for track in tracks {
        let manifest=directory.appendingPathComponent(track+"-manifest.json")
        guard let data=try? Data(contentsOf:manifest),let value=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else{open.append(track);continue}
        if value["audio_cleaned"] as? Bool==true {continue}
        // An unsealed journal needs crash recovery first; its chunks are not final.
        guard value["ended"] as? Bool==true else{open.append(track);continue}
        ready.append(track)
    }
    let before=storedBytes()
    var result=MeetingAudioChunkFile.compressSealedChunks(in:directory,tracks:ready)
    result["type"]="session_audio_compression";result["cache_id"]=directory.lastPathComponent
    result["tracks"]=ready;result["open_tracks"]=open
    result["stored_bytes_before"]=before;result["stored_bytes_after"]=storedBytes()
    return result
}
