#!/usr/bin/env python3
"""End-to-end tests for merc v0.3.0 features (flexible flags, presets, worktree, tail, stop, retry, watch --all, gemini, top, stats)."""
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
MERC = ROOT / 'merc'

MOCK_CODEX = r'''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path

args = sys.argv[1:]
prompt = sys.stdin.read()
home = Path(os.environ['HOME'])
attempts_file = home / 'codex-attempts.txt'
out_file = args[args.index('-o') + 1] if '-o' in args else None

if 'SLEEP-FOREVER' in prompt:
    print(json.dumps({'type': 'thread.started', 'thread_id': '01999999-aaaa-bbbb-cccc-000000000099'}), flush=True)
    time.sleep(30)
    sys.exit(0)

if 'RETRY-ONCE' in prompt:
    prev = int(attempts_file.read_text()) if attempts_file.exists() else 0
    attempts_file.write_text(str(prev + 1))
    if prev == 0:
        print(json.dumps({'type': 'thread.started', 'thread_id': '01999999-aaaa-bbbb-cccc-000000000077'}), flush=True)
        print('HTTP 503 server_error: temporary outage', file=sys.stderr, flush=True)
        sys.exit(1)

tid = '01999999-aaaa-bbbb-cccc-000000000077'
msg = f'CODEX_OK:{prompt.strip()}'
print(json.dumps({'type': 'thread.started', 'thread_id': tid}), flush=True)
print(json.dumps({'type': 'item.started', 'item': {'type': 'command_execution', 'command': 'echo hi'}}), flush=True)
print(json.dumps({'type': 'item.completed', 'item': {'type': 'command_execution', 'command': 'echo hi', 'exit_code': 0}}), flush=True)
print(json.dumps({'type': 'item.completed', 'item': {'type': 'agent_message', 'text': msg}}), flush=True)
print(json.dumps({'type': 'turn.completed', 'usage': {'input_tokens': 1200, 'cached_input_tokens': 300, 'output_tokens': 45}}), flush=True)
if out_file:
    Path(out_file).write_text(msg)
'''

MOCK_GEMINI = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
mode = 'resume' if '--resume' in args else 'init'
prompt = args[args.index('-p') + 1] if '-p' in args else ''
sid = args[args.index('--resume') + 1] if '--resume' in args else 'gem-session-001'
log = Path(os.environ['HOME']) / 'gemini-calls.jsonl'
with log.open('a') as f:
    f.write(json.dumps({'mode': mode, 'args': args, 'prompt': prompt}) + '\n')

print(json.dumps({'type': 'init', 'session_id': sid, 'model': 'gemini-test'}), flush=True)
print(json.dumps({'type': 'tool_use', 'tool_name': 'read_file'}), flush=True)
print(json.dumps({'type': 'tool_result', 'tool_name': 'read_file', 'status': 'ok'}), flush=True)
print(json.dumps({'type': 'message', 'role': 'assistant', 'content': f'GEM_{mode.upper()}:'}), flush=True)
print(json.dumps({'type': 'message', 'role': 'assistant', 'content': prompt.strip()}), flush=True)
print(json.dumps({'type': 'result', 'stats': {'input_tokens': 800, 'cached_tokens': 100, 'output_tokens': 25}}), flush=True)
'''


class V030Tests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='merc-v030-')
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.cfg = self.home / 'cfg'
        self.repo = self.home / 'repo'
        self.repo.mkdir()
        for name, body in (('codex', MOCK_CODEX), ('gemini', MOCK_GEMINI)):
            p = self.bin / name
            p.write_text(body)
            p.chmod(stat.S_IRWXU)
        self.env = {
            'HOME': str(self.home),
            'PATH': f"{self.bin}:/opt/homebrew/bin:/usr/bin:/bin",
            'MERC_CONFIG_DIR': str(self.cfg),
            'MERC_RETRY_DELAYS': '0 0 0',
        }
        subprocess.run(['git', 'init', '-b', 'main'], cwd=self.repo, check=True, capture_output=True)
        subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=self.repo, check=True)
        subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=self.repo, check=True)
        (self.repo / 'README.md').write_text('# Demo\n')
        subprocess.run(['git', 'add', 'README.md'], cwd=self.repo, check=True)
        subprocess.run(['git', 'commit', '-m', 'init'], cwd=self.repo, check=True, capture_output=True)

    def run_cli(self, *args, ok=True, timeout=20):
        res = subprocess.run(
            ['/bin/bash', str(MERC), *map(str, args)],
            cwd=self.repo,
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

    def test_presets_flexible_flags_retry_tail_stop_stats_top_worktree(self):
        # 1. Presets CRUD
        self.run_cli('preset', 'set', 'c-dev', '--engine', 'codex', '--', '-m', 'mock-model', '--sandbox', 'workspace-write')
        self.assertIn('c-dev\tcodex', self.run_cli('preset', 'list').stdout)
        show = json.loads(self.run_cli('preset', 'show', 'c-dev').stdout)
        self.assertEqual(show['engine'], 'codex')

        # 2. Flexible flag order + preset + git worktree on open
        self.run_cli('--owner', 'o1', 'open', 'w1', '--preset', 'c-dev', '--controller', 'lead', '--worktree', 'feat/wt1', '--dir', self.repo)
        wt_path = self.home / '.local/state/merc/owners/owner-o1.state/worktrees/w1'
        self.assertTrue(wt_path.is_dir())
        listed = self.run_cli('--owner', 'o1', 'list').stdout
        self.assertIn('w1\topen\tcodex', listed)

        # 3. Transient error auto-retry + usage/duration recorded + tail formatting
        self.run_cli('--owner', 'o1', 'send', 'w1', 'RETRY-ONCE')
        turn = json.loads(self.run_cli('--owner', 'o1', 'wait', 'w1', '--json').stdout)
        self.assertEqual(turn['exit_code'], 0)
        self.assertEqual(turn['retries'], 1)
        self.assertEqual(turn['usage']['input_tokens'], 1200)
        self.assertGreaterEqual(turn['duration_ms'], 0)
        tailed = self.run_cli('--owner', 'o1', 'tail', 'w1', '-n', '20').stdout
        self.assertIn('[cmd+] echo hi', tailed)
        self.assertIn('[usage] in=1200 cached=300 out=45', tailed)

        # 4. Stop interrupts active detached turn while preserving session
        self.run_cli('--owner', 'o1', 'send', 'w1', 'SLEEP-FOREVER')
        time.sleep(0.3)
        self.assertIn('w1\trunning\tcodex', self.run_cli('--owner', 'o1', 'list').stdout)
        stopped = self.run_cli('--owner', 'o1', 'stop', 'w1').stdout
        self.assertIn('session preserved', stopped)
        time.sleep(0.2)
        self.assertIn('w1\topen\tcodex\t01999999-aaaa-bbbb-cccc-000000000077', self.run_cli('--owner', 'o1', 'list').stdout)

        # 5. Dirty worktree blocks close --cleanup-worktree; clean worktree removes cleanly
        (wt_path / 'dirty.txt').write_text('dirty')
        err = self.run_cli('--owner', 'o1', 'close', '--cleanup-worktree', 'w1', ok=False).stderr
        self.assertIn('uncommitted changes', err)
        (wt_path / 'dirty.txt').unlink()

        # 6. Pending ask shows in top --once; stats --json aggregates usage
        self.run_cli('--owner', 'o1', 'msg', 'post', '--from', 'w1', '--to', 'lead', 'progress note')
        asker = subprocess.Popen(
            ['/bin/bash', str(MERC), '--owner', 'o1', 'msg', 'ask', '--from', 'w1', '--to', 'lead', '--timeout', '10', 'need decision?'],
            cwd=self.repo, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        time.sleep(0.5)
        top_out = self.run_cli('--owner', 'o1', 'top', '--once').stdout
        self.assertIn('merc top | owner=o1', top_out)
        self.assertIn('feat/wt1', top_out)
        self.assertIn('need decision?', top_out)
        inbox = json.loads(self.run_cli('--owner', 'o1', 'msg', 'inbox', '--for', 'lead').stdout)
        ask_id = [m['id'] for m in inbox['messages'] if m['kind'] == 'ask'][0]
        self.run_cli('--owner', 'o1', 'msg', 'reply', '--from', 'lead', '--to-msg', ask_id, 'go ahead')
        a_out, a_err = asker.communicate(timeout=10)
        self.assertEqual(asker.returncode, 0, a_out + a_err)
        self.assertEqual(json.loads(a_out)['body'], 'go ahead')
        stats = json.loads(self.run_cli('--owner', 'o1', 'stats', '--json').stdout)
        self.assertEqual(stats['totals']['turns'], 1)
        self.assertEqual(stats['totals']['retries'], 1)
        self.assertEqual(stats['totals']['input_tokens'], 1200)

        # 7. Clean worktree removal
        closed = self.run_cli('--owner', 'o1', 'close', 'w1', '--cleanup-worktree').stdout
        self.assertIn('Removed clean worktree', closed)
        self.assertFalse(wt_path.exists())

        # Preset remove
        self.run_cli('preset', 'rm', 'c-dev')
        self.assertEqual(self.run_cli('preset', 'list').stdout.strip(), '')

    def test_gemini_engine_and_msg_watch_all(self):
        # Reserved Gemini flag rejected before state creation
        self.run_cli('--owner', 'g1', 'open', '--engine', 'gemini', 'bad', '--dir', self.repo, '--', '--resume', 'abc', ok=False)

        # Open gemini worker + send 2 turns (init -> resume)
        self.run_cli('--owner', 'g1', 'open', 'gm1', '--engine', 'gemini', '--dir', self.repo)
        self.run_cli('--owner', 'g1', 'send', 'gm1', 'hello gemini')
        watched = json.loads(self.run_cli('--owner', 'g1', 'msg', 'watch', '--for', 'lead', '--all', '--timeout', '10').stdout)
        self.assertEqual(watched['source'], 'merc')
        ev1 = watched['events'][0]
        self.assertEqual(ev1['engine'], 'gemini')
        self.assertEqual(ev1['session_id'], 'gem-session-001')
        self.assertEqual(ev1['last_assistant_message'], 'GEM_INIT:hello gemini')
        self.assertEqual(ev1['usage']['input_tokens'], 800)

        self.run_cli('--owner', 'g1', 'send', 'gm1', 'second turn')
        ev2 = json.loads(self.run_cli('--owner', 'g1', 'wait', 'gm1', '--after', '1', '--json').stdout)
        self.assertEqual(ev2['seq'], 2)
        self.assertEqual(ev2['last_assistant_message'], 'GEM_RESUME:second turn')

        # tail & stats for gemini
        tailed = self.run_cli('--owner', 'g1', 'tail', 'gm1').stdout
        self.assertIn('[init] session=gem-session-001', tailed)
        self.assertIn('[tool+] read_file', tailed)
        stats = json.loads(self.run_cli('--owner', 'g1', 'stats', '--json').stdout)
        self.assertEqual(stats['totals']['turns'], 2)
        self.assertEqual(stats['totals']['input_tokens'], 1600)

        # clear resets gemini session id
        self.run_cli('--owner', 'g1', 'clear', 'gm1')
        self.assertIn('gm1\topen\tgemini\t-\t', self.run_cli('--owner', 'g1', 'list').stdout)

        # watch --all --since-now catches new message posted after watch starts
        self.run_cli('--owner', 'g1', 'msg', 'post', '--from', 'gm1', '--to', 'lead', 'old msg')
        watcher = subprocess.Popen(
            ['/bin/bash', str(MERC), '--owner', 'g1', 'msg', 'watch', '--for', 'lead', '--all', '--since-now', '--timeout', '10'],
            cwd=self.repo, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        time.sleep(0.7)
        self.run_cli('--owner', 'g1', 'msg', 'post', '--from', 'gm1', '--to', 'lead', 'fresh msg')
        out, err = watcher.communicate(timeout=10)
        self.assertEqual(watcher.returncode, 0, out + err)
        res = json.loads(out)
        self.assertEqual(res['source'], 'bus')
        self.assertEqual(res['messages'][0]['body'], 'fresh msg')

        self.run_cli('--owner', 'g1', 'close', 'gm1')


if __name__ == '__main__':
    unittest.main(verbosity=2)
