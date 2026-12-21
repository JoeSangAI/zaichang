import Foundation

// Deliberately narrow local language rule, not general identity inference. Names
// must be stated by the same acoustic speaker in two independent introductions.
// Mentioning, quoting, addressing or discussing someone never names the speaker.
struct SemanticNameEvidence:Codable,Equatable {
    let id:String;let revision:Int;let start:Double;let end:Double
}
struct SessionSemanticName:Codable,Equatable {
    let key:SessionSpeakerKey;let name:String;let support:[SemanticNameEvidence]
}
/// A host inviting somebody to speak is not a self-introduction. This cue
/// can only corroborate a separate acoustic match for a subsequent response.
struct MeetingRollCall {
    let parent:String
    let caller:SessionSpeakerKey
    let start:Double
    let personID:String
    // Require an explicit transfer of the floor. Match the address in
    // either position; a directory match alone never constitutes a handoff.
    private static let addressToken=#"(\p{Han}{2,4}?|[\p{Latin}][\p{Latin}'’-]{1,23})"#
    private static let invitations=[
        #"^(?:(?:好的?|那|来|下一位|接下来|下面)[，,。 ]+)?"# + addressToken + #"[，,、：: ]*(?:(?:哎|嗯|啊|呃)[，, ]*)?(?:你(?:先|也)?(?:来(?:吧|一下)?|说(?:一下|说)?|讲(?:一下|讲)?|汇报(?:一下)?)|轮到你了|到你了|你呢|请(?:你)?(?:讲|说|汇报))(?:[，,。！？!? ]|$)"#,
        #"^(?:(?:接下来|下面|现在)[，, ]*)?(?:有请|请|轮到|交给|下一位是)\s*"# + addressToken + #"(?:来|发言|分享|说|讲|汇报|接着|[，,。！？!? ]|$)"#,
        #"^(?:over to|let['’]s hear from|next up is)\s+"# + addressToken + #"(?:[,.!? ]|$)"#,
        #"^"# + addressToken + #"[, ]+(?:over to you|your turn|go ahead|you['’]re next)(?:[,.!? ]|$)"#
    ].compactMap{try? NSRegularExpression(pattern:$0,options:.caseInsensitive)}
    static func address(_ raw:String)->String? {
        let text=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard text.count<=300 else{return nil}
        for invitation in invitations {
            if let match=invitation.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
               let range=Range(match.range(at:1),in:text) {return String(text[range])}
        }
        return nil
    }
    static func resolve(_ heard:String,people:[VoiceprintPerson],addresses:[String:String])->String? {
        func sound(_ text:String)->String {
            (text.applyingTransform(.toLatin,reverse:false) ?? text).folding(options:[.diacriticInsensitive,.caseInsensitive],locale:Locale(identifier:"zh_CN"))
        }
        let spoken=sound(heard)
        let matches=people.filter{person in
            guard person.enabled else{return false}
            let name=person.name
            return name==heard || addresses[heard.lowercased()]==name || sound(name)==spoken ||
                (heard.count==2 && (3...4).contains(name.count) && sound(String(name.suffix(2)))==spoken)
        }
        return matches.count==1 ? matches[0].id:nil
    }
    static func withdrawn(_ text:String)->Bool {
        text.range(of:#"(先+叫|不对|等一下|等一等|先别|换一个|等会儿|actually|hold on|never mind)"#,options:[.regularExpression,.caseInsensitive]) != nil
    }
    static func cue(_ event:[String:Any],heard:String,people:[VoiceprintPerson],addresses:[String:String])->Self? {
        let boundary=TranscriptTimeline.speakerRuns(event).first ?? event
        guard event["final"] as? Bool==true,event["end_time_known"] as? Bool==true,
              (event["quality_flags"] as? [String] ?? []).isEmpty,
              let id=event["segment_id"] as? String,let text=event["text"] as? String,
              !withdrawn(text),
              let start=event["start"] as? Double,start.isFinite,
              let caller=SessionSpeakerKey.from(boundary),boundary["reading_echo_of"]==nil,
              let person=resolve(heard,people:people,addresses:addresses),
              let end=boundary["end"] as? Double,end.isFinite,end>start else{return nil}
        return Self(parent:id,caller:caller,start:end,personID:person)
    }
}

/// The last checkpoint and the handoff wording from an actual live meeting,
/// without a recording, transcript or person identifier.
func checkLiveSpeakerInputs()throws {
    let bytes=MeetingAudioChunkFile.sealedBytes
    for n in [1,127] {
        let rows=(0...n).map{["index":$0,"bytes":$0==n ? 0:bytes,"start_sample":$0*(bytes/2)] as [String:Any]}
        guard MeetingAudioChunkFile.voiceChunks(rows,manifest:["ended":false],written:bytes*n,live:true).count==n,
              MeetingAudioChunkFile.voiceChunks(rows,manifest:["ended":true],written:bytes*n,live:true).count==rows.count else{throw Failure(code:"live_speaker_chunks")}
    }
    guard MeetingRollCall.withdrawn("不，先先叫叫那个"),
          MeetingRollCall.address("组长，哎，你先来吧。")=="组长",
          MeetingRollCall.address("我改天带你去见一下组长。")==nil else{throw Failure(code:"live_speaker_inputs")}
}

struct LocalSemanticNames {
    private struct Intro {let key:SessionSpeakerKey;let name:String;let ref:SemanticNameEvidence}
    private var introductions:[String:Intro]=[:]
    static func explicitIntroduction(_ text:String)->String? {
        let text=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard text.count<=200,!text.contains(where:{"\"'“”‘’「」『』？?".contains($0)}) else{return nil}
        // Only a complete literal self-naming sentence. Role claims, quoted speech
        // and introductions embedded in a longer narrative remain unsupported.
        let pattern="^(?:(?:大家好|你好|您好)[，,。!！ ]*)?(?:我叫|我的名字是|我的名字叫)[ ]*([\\p{Han}]{2,4}|[A-Za-z][A-Za-z -]{1,23})[ ]*[。.!！]?$"
        guard let expression=try? NSRegularExpression(pattern:pattern),
              let match=expression.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
              let range=Range(match.range(at:1),in:text) else{return nil}
        let name=String(text[range]).trimmingCharacters(in:.whitespaces)
        let denied:Set<String>=["什么名字","你的名字","一个人","大家","你们","他们","老师","老板","医生","学生","负责人","朋友","someone","nobody","myself"]
        guard !denied.contains(name.lowercased()),!name.hasSuffix("老师"),!name.hasSuffix("经理"),!name.hasSuffix("总") else{return nil}
        if name.unicodeScalars.allSatisfy({$0.value>=0x3400 && $0.value<=0x9fff}) {
            let surnames="赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎鲁韦昌马苗凤花方俞任袁柳鲍史唐费廉岑薛雷贺倪汤滕殷罗毕郝邬安常乐于时傅皮卞齐康伍余元卜顾孟平黄和穆萧尹姚邵湛汪祁毛禹狄米贝明臧计伏成戴谈宋茅庞熊纪舒屈项祝董梁杜阮蓝闵席季麻强贾路娄危江童颜郭梅盛林刁钟徐邱骆高夏蔡田樊胡凌霍虞万支柯管卢莫经房裘缪干解应宗丁宣邓郁单杭洪包诸左石崔吉龚程嵇邢滑裴陆荣翁荀羊甄曲封芮储靳段富巫乌焦巴弓牧隗山谷车侯宓蓬全郗班仰秋仲伊宫宁仇栾暴甘钭厉戎祖武符刘景詹束龙叶幸司韶郜黎蓟薄印宿白怀蒲台从鄂索咸籍赖卓蔺屠蒙池乔阴胥能苍双闻莘党翟谭贡劳逄姬申扶堵冉宰郦雍郤璩桑桂濮牛寿通边扈燕冀郏浦尚农温别庄晏柴瞿阎充慕连茹习艾鱼容向古易慎戈廖庾终暨居衡步都耿满弘匡国文寇广禄阙东欧殳沃利蔚越夔隆师巩厍聂晁勾敖融冷訾辛阚那简饶空曾毋沙乜养鞠须丰巢关蒯相查后荆红游竺权逯盖益桓公"
            guard let first=name.first,surnames.contains(first) else{return nil}
        }
        return name
    }
    mutating func observe(_ event:[String:Any])->Set<SessionSpeakerKey> {
        guard let id=event["segment_id"] as? String,id.count<=256 else{return []}
        var changed=Set<SessionSpeakerKey>()
        if let previous=introductions.removeValue(forKey:id) {changed.insert(previous.key)}
        guard event["final"] as? Bool==true,event["end_time_known"] as? Bool==true,
              (event["quality_flags"] as? [String] ?? []).isEmpty,
              let key=SessionSpeakerKey.from(event),
              (event["speaker"] as? [String:Any])?["basis"] as? String=="anonymous_cluster",
              let revision=event["revision"] as? Int,revision>=0,
              let start=event["start"] as? Double,let end=event["end"] as? Double,
              start.isFinite,end.isFinite,start>=0,end-start>=0.8,end-start<=60,
              let text=event["text"] as? String,let name=Self.explicitIntroduction(text),
              introductions.count<1024 else{return changed}
        introductions[id]=Intro(key:key,name:name,ref:SemanticNameEvidence(id:id,revision:revision,start:start,end:end));changed.insert(key)
        return changed
    }
    mutating func restore(_ saved:SessionSemanticName) {for ref in saved.support {introductions[ref.id]=Intro(key:saved.key,name:saved.name,ref:ref)}}
    mutating func discard(_ ids:Set<String>) {for id in ids {introductions.removeValue(forKey:id)}}
    func recommendation(_ key:SessionSpeakerKey)->SessionSemanticName? {
        let rows=introductions.values.filter{$0.key==key}.sorted{$0.ref.start<$1.ref.start}
        guard Set(rows.map(\.name)).count==1,let name=rows.first?.name else{return nil}
        var independent:[SemanticNameEvidence]=[]
        for row in rows where !independent.contains(where:{$0.start<row.ref.end && $0.end>row.ref.start}) {
            independent.append(row.ref);if independent.count==8 {break}
        }
        guard independent.count>=2 else{return nil}
        return SessionSemanticName(key:key,name:name,support:independent)
    }
}
