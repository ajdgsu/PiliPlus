import json
import unittest
from unittest.mock import patch
from subprocess import TimeoutExpired
import run


class ReceiptTests(unittest.TestCase):
    def test_task(self):
        ok = dict(ok=True, submitted=True, stop_state='idle', answer='yes', private='omit')
        result = run.receipt(json.dumps(ok), 0, True)
        self.assertNotIn('private', result)
        self.assertEqual(result['verification'], 'independent-check-required')
        for change in [dict(submitted=False), dict(stop_state='unknown'), dict(answer=None)]:
            with self.assertRaises(ValueError):
                run.receipt(json.dumps(ok | change), 0, True)

    def test_verified_feedback(self):
        for kind in ('blocked', 'clarification', 'answer'):
            for uncertain in (True, False):
                if not uncertain and kind == 'answer':
                    continue
                code = 2 if uncertain else 4
                feedback = dict(type=kind, message='第一行\n第二行？', source='verified-title')
                body = dict(ok=False, submitted=True, mode='title', code=code,
                            kind='stop_unconfirmed' if uncertain else kind,
                            stop_state='unconfirmed' if uncertain else 'idle',
                            feedback=feedback, error='private', help='private')
                result = run.receipt(json.dumps(body), code, True)
                self.assertFalse(result['ok'])
                self.assertNotIn('answer', result)
                self.assertNotIn('private', str(result))
                self.assertEqual(result['feedback'], feedback)
                if uncertain:
                    self.assertEqual(result['verification'], 'inspect-before-retry')
                for change in (dict(mode='panel'), dict(submitted=False), dict(code=99),
                               dict(kind='timeout'), dict(stop_state='unknown'),
                               *(dict(feedback=feedback | delta) for delta in (
                                   dict(source='history'), dict(type='other'), dict(message=' '),
                                   dict(message='测' * 22000), dict(message='\x00'), dict(error='private')))):
                    with self.assertRaises(ValueError):
                        run.receipt(json.dumps(body | change), code, True)

    def test_missing_feedback_never_uses_error(self):
        body = dict(ok=False, submitted=True, code=2, kind='stop_unconfirmed',
                    stop_state='unconfirmed', error='private')
        result = run.receipt(json.dumps(body), 2, True)
        self.assertNotIn('feedback', result)
        self.assertNotIn('private', str(result))
        self.assertEqual(result['verification'], 'inspect-before-retry')

    def test_ready(self):
        for raw in ('', '{}', 'null', '{"ok":true,"submitted":false,"ready":false}'):
            with self.assertRaises(ValueError):
                run.receipt(raw, 0, False)
        result = run.receipt('{"ok":false,"submitted":false,"code":77,"kind":"accessibility"}', 77, False)
        self.assertEqual(result['kind'], 'accessibility')

    def test_transport_and_envelope_must_agree(self):
        error = dict(ok=False, submitted=False, code=77, kind='accessibility')
        for code in (255, -9, 75):
            with self.assertRaises(ValueError):
                run.receipt(json.dumps(error), code, True)
        for key in ('code', 'kind'):
            with self.assertRaises(ValueError):
                run.receipt(json.dumps({k: v for k, v in error.items() if k != key}), 77, False)
        for raw in ['{"ok":false,"submitted":false,"ready":true,"ok":true}',
                    '{"ok":true,"submitted":false,"ready":true,"code":5}']:
            with self.assertRaises(ValueError):
                run.receipt(raw, 0, False)

    @patch('run.sys.argv', ['run.py', 'title'])
    @patch('run.sys.stdin')
    @patch('run.subprocess.run', side_effect=TimeoutExpired('ssh', 270))
    @patch('builtins.print')
    def test_lost_reply(self, output, ssh, stdin):
        stdin.buffer.read.return_value = b'private synthetic task'
        self.assertEqual(run.main(), 1)
        ssh.assert_called_once()
        self.assertNotIn('private', str(ssh.call_args.args))
        self.assertIsNone(json.loads(output.call_args.args[0])['submitted'])


if __name__ == '__main__':
    unittest.main()
