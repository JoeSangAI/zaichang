import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

SCENARIOS = r'''
import Foundation
func o(_ bundle:String?,_ path:String?=nil,input:Bool,output:Bool)->CallPromptObservation {
    CallPromptObservation(bundleID:bundle,executablePath:path,input:input,output:output)
}
let wechatCall=o("com.tencent.xinWeChat",input:true,output:true)
let wechatVoiceNote=o("com.tencent.xinWeChat",input:true,output:false)
let wechatRinging=o("com.tencent.xinWeChat",input:false,output:true)
let zaichang=o("com.joesang.zaichang.standalone.capture",input:true,output:false)
let t0=Date(timeIntervalSince1970:1_000_000)
func at(_ s:Double)->Date {t0.addingTimeInterval(s)}
var result:[String:Bool]=[:]

// Process names seen on a real Mac (2026-12-09 microphone log).
result["classify_wechat"]=CallPromptClassifier.kind(o("com.tencent.xinWeChat",input:true,output:true)) == .wechat
result["classify_dingtalk"]=CallPromptClassifier.kind(o("com.alibaba.DingTalkMac",input:true,output:true)) == .dingtalk
result["classify_dingtalk_meeting"]=CallPromptClassifier.kind(o("5ZSL2CJU2T.com.dingtalk.meeting",input:true,output:true)) == .dingtalk
result["ringing_arms_poll"]=CallPromptState.callAppActive([o("com.tencent.xinWeChat",input:false,output:true)])
result["idle_does_not_poll"] = !CallPromptState.callAppActive([o("com.apple.CoreSpeech",input:true,output:false)])
result["classify_dictation_ignored"]=CallPromptClassifier.kind(o("com.apple.CoreSpeech",input:true,output:false)) == nil
result["zaichang_capture_is_recording"]=CallPromptState.zaichangRecording([zaichang])

do { // A call that settles gets one card, not before 1.5 s.
    var s=CallPromptState()
    let first=s.step(now:at(0),observations:[wechatCall])
    result["waits_before_offer"]=first == [.recheck(at(1.5))]
    result["offers_after_settle"]=s.step(now:at(1.6),observations:[wechatCall]) == [.showConnected(.wechat)]
    result["offers_once"]=s.step(now:at(5),observations:[wechatCall]).isEmpty
    result["call_end_waits_a_moment"]=s.step(now:at(8),observations:[]) == [.recheck(at(9.5))]
    result["call_end_hides_offer"]=s.step(now:at(9.6),observations:[]) == [.hide]
}
do { // Voice notes and ringing are not calls.
    var s=CallPromptState()
    _=s.step(now:at(0),observations:[wechatVoiceNote]);_=s.step(now:at(0),observations:[wechatRinging])
    result["voice_note_ignored"]=s.step(now:at(3),observations:[wechatVoiceNote]).isEmpty
    result["ringing_ignored"]=s.step(now:at(3),observations:[wechatRinging]).isEmpty
}
do { // Already recording: nothing to offer.
    var s=CallPromptState()
    _=s.step(now:at(0),observations:[wechatCall,zaichang])
    result["no_offer_while_recording"]=s.step(now:at(3),observations:[wechatCall,zaichang]).isEmpty
}
do { // The user starts 在场 by hand while the card is up.
    var s=CallPromptState()
    _=s.step(now:at(0),observations:[wechatCall]);_=s.step(now:at(2),observations:[wechatCall])
    result["manual_start_hides_offer"]=s.step(now:at(4),observations:[wechatCall,zaichang]) == [.hide]
}
do { // Started from the card; the call ends while recording.
    var s=CallPromptState()
    _=s.step(now:at(0),observations:[wechatCall]);_=s.step(now:at(2),observations:[wechatCall])
    s.didRequestRecording(.wechat)
    result["recording_keeps_quiet"]=s.step(now:at(4),observations:[wechatCall,zaichang]).isEmpty
    // Real WeChat call 12-10: the call and 在场's microphone both blinked off for a moment.
    result["blink_is_not_call_end"]=s.step(now:at(50),observations:[zaichang]) == [.recheck(at(51.5))]
    result["blink_recovers_quietly"]=s.step(now:at(50.5),observations:[wechatCall]) == [.recheck(at(52))]
    result["blink_quiet_after"]=s.step(now:at(52.1),observations:[wechatCall,zaichang]).isEmpty
    _=s.step(now:at(60),observations:[zaichang])
    result["call_end_offers_stop"]=s.step(now:at(61.6),observations:[zaichang]) == [.showEnded(.wechat)]
    result["mic_blink_keeps_stop_card"]=s.step(now:at(62),observations:[]) == [.recheck(at(63.5))]
    _=s.step(now:at(62.5),observations:[zaichang])
    _=s.step(now:at(70),observations:[])
    result["stopped_elsewhere_hides"]=s.step(now:at(71.6),observations:[]) == [.hide]
}
do { // A call nobody recorded ends: no stop card.
    var s=CallPromptState()
    _=s.step(now:at(0),observations:[wechatCall]);_=s.step(now:at(2),observations:[wechatCall]);s.dismissed()
    _=s.step(now:at(30),observations:[])
    result["unrecorded_call_end_quiet"]=s.step(now:at(32),observations:[]).isEmpty
    _=s.step(now:at(40),observations:[wechatCall])
    result["next_call_offered_again"]=s.step(now:at(42),observations:[wechatCall]) == [.showConnected(.wechat)]
}
do { // The hand-off file is read once and a stale click is dropped.
    let root=URL(fileURLWithPath:CommandLine.arguments[1])
    let phone=CallPromptRequest(action:.start,kind:.phone,requestedAt:at(0))
    try! phone.write(root:root)
    result["request_roundtrip"]=CallPromptRequest.consumeAll(root:root,now:at(2)) == [phone]
    result["request_read_once"]=CallPromptRequest.consumeAll(root:root,now:at(3)).isEmpty
    try! CallPromptRequest(action:.start,kind:.phone,requestedAt:at(0)).write(root:root)
    result["stale_request_dropped"]=CallPromptRequest.consumeAll(root:root,now:at(120)).isEmpty
    let a=CallPromptRequest(action:.start,kind:.wechat)
    let b=CallPromptRequest(action:.start,kind:.wechat)
    let cancel=a.followup(.cancel)
    try! a.write(root:root)
    try! cancel.write(root:root)
    try! b.write(root:root)
    let revoked=a.revoked(in:root)
    let received=CallPromptRequest.consumeAll(root:root)
    // Date uses a different epoch internally. A roundtrip through Unix seconds
    // may differ by one sub-microsecond ULP. Compare every field explicitly.
    result["back_to_back_calls_do_not_erase_cancellation"]=revoked && received.count==2 &&
        zip(received,[cancel,b]).allSatisfy { actual,expected in
            actual.targets(expected) && actual.action==expected.action &&
            abs(actual.requestedAt.timeIntervalSince(expected.requestedAt))<0.000001
        }
    result["claimed_requests_are_not_replayed"]=CallPromptRequest.consumeAll(root:root).isEmpty && !b.revoked(in:root)
}
// Real timing regression. A second call was accepted during the previous
// meeting's automatic save. The UI took 25.324 s to get its first frame.
let early=CallPromptRequest(action:.start,kind:.wechat,requestedAt:at(0))
let again=CallPromptRequest(action:.start,kind:.wechat,requestedAt:at(0))
result["same_click_only"]=early.followup(.stop).targets(early) && !early.followup(.stop).targets(again)
result["hangup_targets_pending_start"]=early.followup(.cancel).targets(early)
result["must_still_be_live_before_start"]=early.mayStart(at:at(0.604),observations:[wechatCall]) &&
    !early.mayStart(at:at(2),observations:[wechatVoiceNote]) &&
    !early.mayStart(at:at(2),observations:[wechatRinging])
result["do_not_record_late"] = !early.mayStart(at:at(25.324),observations:[wechatCall])
result["do_not_cross_apps"] = !early.mayStart(at:at(0.604),observations:[o("com.alibaba.DingTalkMac",input:true,output:true)])
result["cancel_cannot_become_start"] = !early.followup(.cancel).mayStart(at:Date(),observations:[wechatCall])
print(String(data:try! JSONSerialization.data(withJSONObject:result,options:.sortedKeys),encoding:.utf8)!)
'''


class CallPromptTests(unittest.TestCase):
    def test_call_prompt_decisions(self):
        with tempfile.TemporaryDirectory(prefix='call-prompt-') as temp:
            folder = Path(temp)
            (folder / 'main.swift').write_text(SCENARIOS)
            subprocess.run(['xcrun', 'swiftc', '-module-cache-path', str(folder / 'cache'),
                            str(ROOT / 'native/CallPromptShared.swift'), str(folder / 'main.swift'),
                            '-o', str(folder / 'check')],
                           check=True, capture_output=True, timeout=900)
            (folder / 'data').mkdir()
            result = subprocess.run([str(folder / 'check'), str(folder / 'data')], check=True,
                                    capture_output=True, text=True, timeout=10)
        observed = json.loads(result.stdout)
        self.assertEqual(observed, {name: True for name in observed}, result.stdout)
        self.assertGreaterEqual(len(observed), 28)


if __name__ == '__main__':
    unittest.main()
