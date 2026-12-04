import unittest

import companion_transcript as ct

BASE = 1_000_000.0


def turn(i, text, start, speaker, source='会议应用', length=None):
    end = start + (length or 6.0)
    return {'id': f't{i}', 'parent': f'p{i}', 'text': text, 'speaker': speaker, 'origin': 'anonymous',
            'source': source, 'start': start, 'end': end, 'abs_s': BASE + start, 'abs_e': BASE + end}


def said(i, account, text, start, length=None):
    return {'id': f'x{i}', 'account': account, 'text': text, 'offset_s': start,
            'offset_e': start + (length or 6.0)}


LINES = ['今天我们先把图书馆的开放时间对一下', '上个月来借书的读者一共是十六位', '下周二之前把活动海报贴出来',
         '儿童阅览室的桌椅还差四张', '志愿者名单要和去年的做个对比', '这个方案先报给馆长看一下',
         '新书的登记流程还是原来那套', '每周五之前把借阅记录整理好']


class CompanionTranscript(unittest.TestCase):
    def meeting(self, shift=3.0):
        # A remote speaker heard through the meeting app the whole time; the room
        # microphone stops after 60 s, but the room account keeps talking.
        turns, external = [], []
        for i, text in enumerate(LINES):
            t = i * 20.0
            turns.append(turn(i, text, t, '发言人 1'))
            external.append(said(i, '远端甲', text, t - shift))
        room = ['我这边补充一点情况', '客户那边已经同意了', '价格还可以再谈一谈', '我们周四再碰一次']
        for j, text in enumerate(room):
            t = 10.0 + j * 40.0
            if t < 60:
                turns.append(turn(100 + j, text, t, '主持人', source='我的麦克风'))
            external.append(said(100 + j, '会议室账号', text, t - shift))
        external.append(said(200, '远端甲', '会前先等一下其他人', -30 - shift))
        return sorted(turns, key=lambda t: t['abs_s']), external

    def test_one_original_where_zaichang_listened_fill_where_it_did_not(self):
        turns, external = self.meeting()
        result = ct.cross_check(turns, external, BASE, shift=3.0)
        added = {e['text'] for e in result['placed'] if not e['covered']}
        # The room account after the microphone dropped, and what was said before 在场 started.
        self.assertEqual(added, {'价格还可以再谈一谈', '我们周四再碰一次', '会前先等一下其他人'})
        during, before = ct.companion_rows(result, BASE, '会议录制')
        self.assertEqual([r['text'] for r in before], ['会前先等一下其他人'])
        self.assertTrue(all(r['start'] >= 0 and r['account'] == '会议室账号' for r in during))

    def test_differently_worded_line_while_listening_is_not_a_gap(self):
        turns, external = self.meeting()
        external.append(said(300, '远端甲', '完全不同的一句话说法', 81))
        result = ct.cross_check(turns, external, BASE, shift=3.0)
        extra = next(e for e in result['placed'] if e['id'] == 'x300')
        self.assertTrue(extra['covered'] and extra['differs'])

    def test_naming_needs_a_confirmed_person_and_one_voice(self):
        turns, external = self.meeting()
        result = ct.cross_check(turns, external, BASE, shift=3.0)
        named = ct.naming(result, {'远端甲': '甲'})
        self.assertEqual({d['account']: d['action'] for d in named['decisions']}, {'远端甲': 'name'})
        self.assertTrue(named['sentences'] and set(named['sentences'].values()) == {'甲'})
        unconfirmed = ct.naming(result, {})
        self.assertEqual(unconfirmed['decisions'][0]['why'], '账号对应的人未经确认')
        self.assertFalse(unconfirmed['sentences'])
        # An existing voiceprint name that disagrees with the account is left to a person.
        for t in result['turns']:
            if t['speaker'] == '发言人 1':
                t['speaker'] = '乙'
        conflict = ct.naming(result, {'远端甲': '甲'})
        self.assertEqual(conflict['decisions'][0]['action'], 'skip')
        self.assertFalse(conflict['sentences'])

    def test_interleaved_voices_on_one_account_are_not_named_without_a_voice_check(self):
        turns, external = self.meeting()
        for t in turns:
            if t['speaker'] == '发言人 1' and int(t['id'][1:]) % 2:
                t['speaker'] = '发言人 2'
        result = ct.cross_check(turns, external, BASE, shift=3.0)
        named = ct.naming(result, {'远端甲': '甲'})
        decision = next(d for d in named['decisions'] if d['account'] == '远端甲')
        self.assertEqual(decision['action'], 'skip')
        self.assertFalse(named['sentences'])

        class Same:
            def similarity(self, *args):
                return 0.93
        same = ct.naming(result, {'远端甲': '甲'}, Same())
        self.assertEqual(next(d for d in same['decisions'] if d['account'] == '远端甲')['action'], 'name')

        class Different:
            def similarity(self, *args):
                return 0.2
        shared = ct.naming(result, {'远端甲': '甲'}, Different())
        self.assertIn('多人共用', next(d for d in shared['decisions'] if d['account'] == '远端甲')['why'])

    def test_voices_that_follow_one_another_are_one_person(self):
        turns, external = self.meeting()
        for t in turns:
            if t['speaker'] == '发言人 1' and t['start'] >= 80:
                t['speaker'] = '发言人 5'      # 在场 restarted the capture and renumbered
        result = ct.cross_check(turns, external, BASE, shift=3.0)
        named = ct.naming(result, {'远端甲': '甲'})
        decision = next(d for d in named['decisions'] if d['account'] == '远端甲')
        self.assertEqual((decision['action'], sorted(decision['voices'])), ('name', ['发言人 1', '发言人 5']))


if __name__ == '__main__':
    unittest.main()
