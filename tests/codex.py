#!/usr/bin/env python3
"""Exercise merc --engine codex against a mock codex binary on PATH."""
import json
import os
from pathlib import Path
import pty
import signal
import stat
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
MERC = ROOT / 'merc'

MOCK_CODEX = r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path

args = sys.argv[1:]
home = Path(os.environ['HOME'])
log = home / 'mock-codex-calls.jsonl'
prompt = sys.stdin.read()

out_file = None
if '-o' in args:
    out_file = args[args.index('-o') + 1]

mode = 'fail' if 'TRIGGER-FAIL' in prompt else ('resume' if len(args) > 1 and args[1] == 'resume' else 'exec')
rec = {'args': args, 'cwd': os.getcwd(), 'prompt': prompt, 'mode': mode}
with log.open('a') as f:
    f.write(json.dumps(rec) + '\n')

if 'PTY-HUP-CHECK' in prompt:
    def on_hup(_sig, _frame):
        sys.exit(129)
    signal.signal(signal.SIGHUP, on_hup)
    marker = home / 'pty-hup-marker.json'
    marker.write_text(json.dumps({
        'pid': os.getpid(),
        'pgid': os.getpgrp(),
        'sid': os.getsid(0),
    }))
    time.sleep(1.2)
    tid = '01999999-aaaa-bbbb-cccc-000000000099'
    msg = 'PTY_HUP_SURVIVED'
    print(json.dumps({'type': 'thread.started', 'thread_id': tid}), flush=True)
    print(json.dumps({'type': 'item.completed', 'item': {'type': 'agent_message', 'text': msg}}), flush=True)
    print(json.dumps({'type': 'turn.completed'}), flush=True)
    if out_file:
        Path(out_file).write_text(msg)
    sys.exit(0)

if 'SLEEP-FOREVER' in prompt:
    child_marker = home / 'sleep-child.pid'
    child = subprocess.Popen(['sleep', '60'])
    child_marker.write_text(json.dumps({'parent': os.getpid(), 'child': child.pid}))
    child.wait()
    sys.exit(0)

if mode == 'fail':
    print(json.dumps({'type': 'thread.started', 'thread_id': '01999999-1111-2222-3333-444444444444'}))
    print(json.dumps({'type': 'turn.failed', 'error': {'message': 'simulated codex error'}}))
    sys.exit(1)

if 'ASK-MIDTURN' in prompt:
    merc = os.environ['MOCK_MERC']
    owner = os.environ['MOCK_OWNER']
    worker = os.environ['MOCK_WORKER']
    ctrl = os.environ['MOCK_CTRL']
    ans = subprocess.check_output(
        [merc, '--owner', owner, 'msg', 'ask', '--from', worker, '--to', ctrl, '--timeout', '10', 'mid-turn question?'],
        text=True,
    )
    reply = json.loads(ans)['body']
    msg = f'ASK_ANSWERED:{reply}'
    tid = '01999999-aaaa-bbbb-cccc-000000000001'
elif mode == 'resume':
    tid = args[-2]
    msg = f'RESUMED:{tid}:{prompt.strip()}'
else:
    tid = '01999999-aaaa-bbbb-cccc-000000000001'
    has_ctrl = '主控会话' in prompt
    msg = f'FIRST:{tid}:ctrl={has_ctrl}:{prompt.strip()}'

print(json.dumps({'type': 'thread.started', 'thread_id': tid}), flush=True)
print(json.dumps({'type': 'item.completed', 'item': {'type': 'agent_message', 'text': msg}}), flush=True)
print(json.dumps({'type': 'turn.completed'}), flush=True)
if out_file:
    Path(out_file).write_text(msg)
'''


class CodexEngineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='merc-codex-')
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.project = self.home / 'repo'
        self.project.mkdir()
        mock = self.bin / 'codex'
        mock.write_text(MOCK_CODEX)
        mock.chmod(stat.S_IRWXU)
        self.env = {
            'HOME': str(self.home),
            'PATH': f"{self.bin}:/opt/homebrew/bin:/usr/bin:/bin",
            'MOCK_MERC': str(MERC),
            'MOCK_OWNER': 'codexowner',
            'MOCK_WORKER': 'w1',
            'MOCK_CTRL': 'lead',
        }

    def run_cli(self, *args, ok=True, timeout=15):
        res = subprocess.run(
            ['/bin/bash', str(MERC), *map(str, args)],
            cwd=self.project,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        if ok:
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        else:
            self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
        return res

    def calls(self):
        log = self.home / 'mock-codex-calls.jsonl'
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def test_reserved_codex_flags_rejected(self):
        for flag in ('--json', '-o', '--output-last-message=/tmp/x', '-C', '--cd=/tmp', '--ephemeral'):
            with self.subTest(flag=flag):
                res = self.run_cli('--owner', 'codexowner', 'open', '--engine', 'codex', 'bad', self.project, '--', flag, ok=False)
                self.assertIn('reserved Codex argument', res.stderr)

    def test_full_codex_lifecycle_and_midturn_bus(self):
        extra_root = str(self.home / 'extra-root')
        opened = self.run_cli(
            '--owner', 'codexowner', '--controller', 'lead',
            'open', '--engine', 'codex', 'w1', self.project,
            '--', '-m', 'test-model', '--sandbox', 'workspace-write', '--add-dir', extra_root, '--color', 'never', '--approve-for-me',
        )
        self.assertIn('codex', opened.stdout)
        listed = self.run_cli('--owner', 'codexowner', 'list').stdout
        self.assertIn('w1\topen\tcodex\t-\t', listed)
        self.assertIn('\tcodex', listed)

        # Compact is rejected for codex
        self.assertIn('claude engine', self.run_cli('--owner', 'codexowner', 'compact', 'w1', ok=False).stderr)

        # First turn captures thread_id and prepends controller prompt
        self.run_cli('--owner', 'codexowner', 'send', 'w1', 'hello codex')
        turn1 = json.loads(self.run_cli('--owner', 'codexowner', 'wait', 'w1', '--json').stdout)
        self.assertEqual(turn1['engine'], 'codex')
        self.assertEqual(turn1['exit_code'], 0)
        self.assertEqual(turn1['session_id'], '01999999-aaaa-bbbb-cccc-000000000001')
        self.assertIn('FIRST:01999999-aaaa-bbbb-cccc-000000000001:ctrl=True:', turn1['last_assistant_message'])
        self.assertEqual(self.run_cli('--owner', 'codexowner', 'read', 'w1').stdout.strip(), turn1['last_assistant_message'])
        first_args = self.calls()[0]['args']
        self.assertIn('--add-dir', first_args)
        self.assertIn(extra_root, first_args)

        # Second turn resumes thread_id and translates sandbox/--add-dir flags
        self.run_cli('--owner', 'codexowner', 'send', 'w1', 'follow up')
        turn2 = json.loads(self.run_cli('--owner', 'codexowner', 'wait', 'w1', '--json').stdout)
        self.assertEqual(turn2['seq'], 2)
        self.assertIn('RESUMED:01999999-aaaa-bbbb-cccc-000000000001:follow up', turn2['last_assistant_message'])
        second_args = self.calls()[1]['args']
        self.assertEqual(second_args[:2], ['exec', 'resume'])
        self.assertIn('sandbox_mode="workspace-write"', second_args)
        self.assertIn(f'sandbox_workspace_write.writable_roots={json.dumps([extra_root])}', second_args)
        self.assertNotIn('--sandbox', second_args)
        self.assertNotIn('--add-dir', second_args)
        self.assertNotIn('--color', second_args)
        self.assertNotIn('--approve-for-me', second_args)

        # Mid-turn ask -> msg watch -> msg reply -> turn completes
        self.run_cli('--owner', 'codexowner', 'send', 'w1', 'ASK-MIDTURN')
        watched = json.loads(self.run_cli('--owner', 'codexowner', 'msg', 'watch', '--for', 'lead', '--after', '0', '--worker', 'w1:2', '--timeout', '10').stdout)
        self.assertEqual(watched['source'], 'bus')
        ask_msg = watched['messages'][0]
        self.assertEqual(ask_msg['body'], 'mid-turn question?')
        self.run_cli('--owner', 'codexowner', 'msg', 'reply', '--from', 'lead', '--to-msg', ask_msg['id'], 'approved-42')
        done = json.loads(self.run_cli('--owner', 'codexowner', 'msg', 'watch', '--for', 'lead', '--after', str(ask_msg['seq']), '--worker', 'w1:2', '--timeout', '10').stdout)
        self.assertEqual(done['source'], 'merc')
        self.assertEqual(done['events'][0]['last_assistant_message'], 'ASK_ANSWERED:approved-42')

        # Failure surfaces cleanly without hanging
        self.run_cli('--owner', 'codexowner', 'send', 'w1', 'TRIGGER-FAIL')
        failed = json.loads(self.run_cli('--owner', 'codexowner', 'wait', 'w1', '--json').stdout)
        self.assertEqual(failed['exit_code'], 1)
        self.assertIn('simulated codex error', failed['last_assistant_message'])

        # Clear resets thread_id so next send starts fresh
        self.run_cli('--owner', 'codexowner', 'clear', 'w1')
        self.assertIn('w1\topen\tcodex\t-\t', self.run_cli('--owner', 'codexowner', 'list').stdout)

        # Close cleans up all state files
        self.run_cli('--owner', 'codexowner', 'close', 'w1')
        self.assertNotIn('w1', self.run_cli('--owner', 'codexowner', 'list').stdout)

    def test_detached_codex_survives_caller_pty_close_and_sighup(self):
        self.run_cli('--owner', 'codexowner', 'open', '--engine', 'codex', 'w_pty', self.project)
        master, slave = pty.openpty()
        proc = subprocess.Popen(
            ['/bin/bash', str(MERC), '--owner', 'codexowner', 'send', 'w_pty', 'PTY-HUP-CHECK'],
            cwd=self.project,
            env=self.env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            start_new_session=True,
            close_fds=True,
        )
        send_sid = proc.pid
        os.close(slave)
        rc = proc.wait(timeout=15)
        self.assertEqual(rc, 0)
        try:
            os.killpg(send_sid, signal.SIGHUP)
        except ProcessLookupError:
            pass
        os.close(master)

        turn = json.loads(self.run_cli('--owner', 'codexowner', 'wait', 'w_pty', '--json', timeout=15).stdout)
        self.assertEqual(turn['exit_code'], 0, turn)
        self.assertEqual(turn['last_assistant_message'], 'PTY_HUP_SURVIVED')
        marker = json.loads((self.home / 'pty-hup-marker.json').read_text())
        self.assertEqual(marker['sid'], marker['pgid'])
        self.assertNotEqual(marker['sid'], send_sid)
        self.run_cli('--owner', 'codexowner', 'close', 'w_pty')

    def test_stop_kills_detached_process_group_tree(self):
        self.run_cli('--owner', 'codexowner', 'open', '--engine', 'codex', 'w_stop', self.project)
        self.run_cli('--owner', 'codexowner', 'send', 'w_stop', 'SLEEP-FOREVER')
        child_marker = self.home / 'sleep-child.pid'
        deadline = time.time() + 10
        while not child_marker.exists() and time.time() < deadline:
            time.sleep(0.1)
        self.assertTrue(child_marker.exists(), 'sleep child marker was not created')
        pids = json.loads(child_marker.read_text())
        self.run_cli('--owner', 'codexowner', 'stop', 'w_stop')
        # Give OS a moment to reap child processes
        dead_deadline = time.time() + 5
        while time.time() < dead_deadline:
            alive = []
            for p in (pids['parent'], pids['child']):
                try:
                    os.kill(p, 0)
                    alive.append(p)
                except ProcessLookupError:
                    pass
            if not alive:
                break
            time.sleep(0.1)
        self.assertEqual(alive, [], f'leftover processes after merc stop: {alive}')
        self.run_cli('--owner', 'codexowner', 'close', 'w_stop')


if __name__ == '__main__':
    unittest.main(verbosity=2)
