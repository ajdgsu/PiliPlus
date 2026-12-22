import asyncio
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from client import connect
import server


class InputTests(unittest.TestCase):
    def test_invalid_stdin_before_connect(self):
        import sys
        for name, limit in [('client.py', 7600), ('run.py', 8192)]:
            for data in (b'\xff', b'x' * limit + '字'.encode()):
                p = subprocess.run([sys.executable, '-B', str(Path(__file__).with_name(name)), 'title'],
                                   input=data, capture_output=True, env={'PATH': '/nonexistent'}, timeout=8)
                self.assertEqual(p.returncode, 2)
                self.assertNotIn(b'Traceback', p.stderr)
                self.assertIn(b'UTF-8', p.stderr)


class MCPTests(unittest.IsolatedAsyncioTestCase):
    async def test_project_stdio(self):
        async with connect() as session:
            tools = {t.name: t for t in (await session.list_tools()).tools}
            self.assertEqual(set(tools), {'skydive_status', 'skydive_task', 'skydive_continue'})
            self.assertFalse(tools['skydive_continue'].annotations.idempotentHint)
            stale = await session.call_tool('skydive_continue', dict(handoff='old', decision='a', remaining='b'))
            self.assertEqual(stale.structuredContent['kind'], 'invalid-handoff')
            self.assertTrue(tools['skydive_status'].annotations.readOnlyHint)
            self.assertFalse(tools['skydive_task'].annotations.idempotentHint)
            for args in [{}, {'task': '  '}, {'task': 'x\x00y'}, {'task': '测' * 2534},
                         {'task': 'private', 'warmOnly': None}, {'task': 'private', 'mode': 'setup'}]:
                result = await session.call_tool('skydive_task', args)
                self.assertTrue(result.isError)
                self.assertFalse(result.structuredContent['submitted'])
                self.assertNotIn('private', result.content[0].text)
            self.assertTrue((await session.call_tool('skydive_status', {'task': 'private'})).isError)

    async def test_stdio_followup_without_desktop(self):
        # Real SDK/server and child process, isolated PATH with no system SSH.
        with tempfile.TemporaryDirectory() as folder:
            ssh = Path(folder) / 'ssh'
            ssh.write_text('''#!/bin/sh
case "$*" in
  *--check*) printf '%s' '{"ok":true,"submitted":false,"ready":true}'; exit 0;;
esac
IFS= read -r line
case "$line" in
  inspect) printf '%s' '{"ok":false,"submitted":true,"mode":"title","code":4,"kind":"clarification","stop_state":"idle","feedback":{"type":"clarification","message":"A or B?","source":"verified-title"}}'; exit 4;;
  *) IFS= read -r choice; IFS= read -r scope
     [ "$choice" = '已确认的决定：B' ] && [ "$scope" = '剩余步骤与限制：read only' ] || exit 1
     printf '%s' '{"ok":true,"submitted":true,"stop_state":"idle","answer":"B"}' ;;
esac
''')
            ssh.chmod(0o700)
            with patch.dict('os.environ', PATH=folder):
                async with connect() as session:
                    first = await session.call_tool('skydive_task', {'task': 'inspect'})
                    self.assertTrue(first.isError)
                    args = dict(handoff=first.structuredContent['handoff'], decision='B', remaining='read only')
                    self.assertFalse((await session.call_tool('skydive_status', {})).isError)
                    result = await session.call_tool('skydive_continue', args)
                    self.assertEqual(result.structuredContent['answer'], 'B')
                    stale = await session.call_tool('skydive_continue', args)
                    self.assertEqual(stale.structuredContent['kind'], 'invalid-handoff')

    async def test_no_duplicate_and_no_shell(self):
        started, release = asyncio.Event(), asyncio.Event()
        async def run(argv, **kwargs):
            self.assertNotIn('private', repr(argv))
            self.assertEqual(kwargs['input'], b'private')
            self.assertIn('--no-activate', argv[-1])
            started.set()
            await release.wait()
            body = dict(ok=True, submitted=True, stop_state='idle', answer='answer', retry_attempts=1)
            return subprocess.CompletedProcess(argv, 0, json.dumps(body).encode())
        with patch.object(server.anyio, 'run_process', side_effect=run) as invoke:
            job = asyncio.create_task(server.call('skydive_task', {'task': 'private', 'warmOnly': True}))
            await asyncio.wait_for(started.wait(), 2)
            second = await server.call('skydive_task', {'task': 'other'})
            self.assertEqual(second.structuredContent['kind'], 'busy')
            release.set()
            self.assertEqual((await job).structuredContent['retry_attempts'], 1)
            invoke.assert_awaited_once()

    async def test_malformed_metadata_cannot_escape_as_success(self):
        ok = dict(ok=True, submitted=True, stop_state='idle', answer='ok')
        for change in [dict(answer='\ud800'), dict(elapsed_ms=float('nan')), dict(launched=1),
                       dict(version={'unexpected': 'private'}), dict(retry_attempts=False)]:
            proc = subprocess.CompletedProcess([], 0, json.dumps(ok | change).encode())
            with patch.object(server.anyio, 'run_process', return_value=proc) as ssh:
                result = await server.call('skydive_task', {'task': 'inspect'})
                self.assertTrue(result.isError)
                self.assertNotIn('private', result.model_dump_json())
                self.assertIsNone(result.structuredContent['submitted'])
                ssh.assert_awaited_once()

    async def test_lost_result(self):
        for code, stdout in [(255, b''), (0, b'null'), (1, b'{"ok":true,"submitted":true}')]:
            with patch.object(server.anyio, 'run_process', return_value=subprocess.CompletedProcess([], code, stdout)) as invoke:
                result = await server.call('skydive_task', {'task': 'private'})
                self.assertTrue(result.isError)
                self.assertIsNone(result.structuredContent['submitted'])
                invoke.assert_awaited_once()

    async def test_handoff(self):
        ask = dict(ok=False, mode='title', submitted=True, code=4, kind='clarification',
                   stop_state='idle', error='private',
                   feedback=dict(type='clarification', source='verified-title', message='选哪个？'))
        ok = dict(ok=True, submitted=True, stop_state='idle', answer='done')
        def proc(body):
            return subprocess.CompletedProcess([], body.get('code', 0), json.dumps(body).encode())
        with patch.object(server.anyio, 'run_process') as ssh:
            ssh.return_value = proc(ask)
            first = await server.call('skydive_task', {'task': 'original'})
            self.assertTrue(first.isError)
            self.assertEqual(json.loads(first.content[0].text), first.structuredContent)
            self.assertEqual(first.structuredContent['feedback'], ask['feedback'])
            self.assertNotIn('private', first.content[0].text)
            args = dict(handoff=first.structuredContent['handoff'], decision='第二份', remaining='仅核对文件名')
            for change in [dict(handoff='wrong'), dict(remaining=' '), dict(decision=None),
                           dict(remaining='测' * 2500), dict(decision='\x00')]:
                self.assertTrue((await server.call('skydive_continue', args | change)).isError)
            ssh.assert_awaited_once()
            ssh.return_value = proc(ok)
            result = await server.call('skydive_continue', args)
            self.assertFalse(result.isError)
            sent = ssh.call_args.kwargs['input'].decode()
            self.assertIn('--no-activate', ssh.call_args.args[0][-1])
            for field in ('decision', 'remaining'):
                self.assertIn(args[field], sent)
            for value in ('original', '选哪个？', args['handoff']):
                self.assertNotIn(value, sent)
            self.assertTrue((await server.call('skydive_continue', args)).isError)
            self.assertEqual(ssh.await_count, 2)
            for kind in ('blocked', 'clarification', 'answer'):
                body = ask | dict(code=2, kind='stop_unconfirmed', stop_state='unconfirmed',
                                  feedback=ask['feedback'] | dict(type=kind))
                ssh.return_value = proc(body)
                result = await server.call('skydive_task', {'task': 'inspect'})
                self.assertTrue(result.isError)
                self.assertIn('feedback', result.structuredContent)
                self.assertNotIn('handoff', result.structuredContent)
                self.assertNotIn('answer', result.structuredContent)

    async def test_expired_and_lost_handoff(self):
        args = dict(handoff='once', decision='first', remaining='read')
        with patch.object(server.anyio, 'run_process', side_effect=TimeoutError) as ssh:
            server.handoff = ('once', 0)
            self.assertTrue((await server.call('skydive_continue', args)).isError)
            ssh.assert_not_awaited()
            server.handoff = ('once', float('inf'))
            lost = await server.call('skydive_continue', args)
            self.assertIsNone(lost.structuredContent['submitted'])
            self.assertTrue((await server.call('skydive_continue', args)).isError)
            ssh.assert_awaited_once()

    async def test_cancellation(self):
        with patch.object(server.anyio, 'run_process', side_effect=asyncio.CancelledError):
            with self.assertRaises(asyncio.CancelledError):
                await server.call('skydive_task', {'task': 'private'})
        self.assertFalse(server.busy)


if __name__ == '__main__':
    unittest.main()
