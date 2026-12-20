#!/usr/bin/env python3
"""Execute the macOS CLI against fake terminal/ps boundaries, never real Claude."""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
FAKE_TMUX = r'''
import json
from pathlib import Path
import shlex
import sys
path = Path.home() / 'terminal.json'
state = json.loads(path.read_text()) if path.exists() else {'next': 0, 'tabs': {}, 'names': {}, 'ids': {}}
action, *args = sys.argv[5:]
if action == 'new-session':
    name = args[args.index('-s') + 1]
    if name in state['names'].values():
        sys.exit('duplicate session: ' + name)
    state['next'] += 1
    sid = '$' + str(state['next'])
    marker = args[args.index('-e') + 1].split('=', 1)[1]
    start = args.index('merc', args.index('-e') + 2) + 1
    state['tabs'][sid] = [shlex.join(args[start:args.index(';')])]
    state['names'][sid] = name
    state['ids'][sid] = marker
    print(sid)
elif action == 'list-panes':
    for sid in state['tabs']:
        print(sid, sid.replace('$', '%'), 0, '999', 1, 1, state['ids'][sid])
    sys.exit(0)
elif action == 'send-keys':
    state['tabs'][args[1].replace('%', '$')].append(args[4])
elif action == 'kill-session':
    del state['tabs'][args[1]], state['names'][args[1]], state['ids'][args[1]]
else:
    raise RuntimeError('Unexpected terminal operation: ' + action)
path.write_text(json.dumps(state))
'''


class OwnershipTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='merc-ownership-')
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.project = self.home / 'trusted project'
        self.project.mkdir()
        self.state = self.home / '.local/state/merc'
        self.terminal = self.home / 'terminal.json'
        fake_tmux = self.bin / 'tmux'
        fake_tmux.write_text(f'#!{sys.executable} -I\n' + FAKE_TMUX)
        fake_tmux.chmod(0o700)
        fake_ps = self.bin / 'ps'
        # Real ps prints the launcher path; the no-claude marker simulates Claude having exited.
        fake_ps.write_text('#!/bin/bash\nif [[ -e "$HOME/tty-unavailable" ]]; then exit 1; elif [[ -e "$HOME/no-claude" ]]; then echo -zsh; else echo /usr/local/bin/claude; fi\n')
        fake_ps.chmod(0o700)
        fake_claude = self.bin / 'claude'
        fake_claude.write_text('#!/bin/bash\nexit 99\n')
        fake_claude.chmod(0o700)
        self.cli = self.home / 'merc'
        source = (ROOT / 'merc').read_text()
        # Replace only external terminal/process boundaries in a disposable copy.
        source = source.replace('/bin/ps', shlex.quote(str(fake_ps)))
        self.cli.write_text(source)
        self.cli.chmod(0o700)
        self.env = {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin'}

    def run_cli(self, *args, ok=True):
        result = subprocess.run(
            ['/bin/bash', str(self.cli), *map(str, args)], cwd=self.project,
            env=self.env, capture_output=True, text=True, timeout=10,
        )
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def terminal_state(self):
        return json.loads(self.terminal.read_text())

    def owner_record(self, owner, name):
        return self.state / 'owners' / f'owner-{owner}.state' / f'{name}.session'

    def close_externally(self, sid):
        state = self.terminal_state()
        del state['tabs'][sid], state['names'][sid], state['ids'][sid]
        self.terminal.write_text(json.dumps(state))

    def test_owner_listing_is_scoped(self):
        self.run_cli('--owner', 'alpha', 'open', 'alpha-worker')
        self.run_cli('--owner', 'beta', 'open', 'beta-worker')
        output = self.run_cli('--owner', 'alpha', 'list')
        self.assertIn('alpha-worker\topen', output)
        self.assertNotIn('beta-worker', output)
        self.assertNotIn('alpha-worker', self.run_cli('list'))

    def test_list_distinguishes_exited_claude_from_open_and_closed_tabs(self):
        self.run_cli('--owner', 'alpha', 'open', 'live')
        self.run_cli('--owner', 'alpha', 'open', 'gone')
        self.close_externally(self.owner_record('alpha', 'gone').read_text().splitlines()[0])
        self.assertIn('live\topen', self.run_cli('--owner', 'alpha', 'list'))
        (self.home / 'no-claude').touch()
        output = self.run_cli('--owner', 'alpha', 'list')
        self.assertIn('live\texited', output)
        self.assertIn('gone\tclosed', output)
        (self.home / 'tty-unavailable').touch()
        self.assertIn('live\tunverified', self.run_cli('--owner', 'alpha', 'list'))

    def test_slash_commands_refuse_when_claude_has_exited(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        sid = self.owner_record('alpha', 'worker').read_text().splitlines()[0]
        (self.home / 'no-claude').touch()
        for action in ['clear', 'compact']:
            self.assertIn('no running Claude', self.run_cli('--owner', 'alpha', action, 'worker', ok=False))
        (self.home / 'no-claude').unlink()
        (self.home / 'tty-unavailable').touch()
        self.assertIn('cannot inspect', self.run_cli('--owner', 'alpha', 'clear', 'worker', ok=False))
        self.assertEqual(len(self.terminal_state()['tabs'][sid]), 1)

    def test_foreign_and_unscoped_mutations_never_touch_terminal(self):
        self.run_cli('--owner', 'alpha', 'open', 'alpha-worker')
        before = self.terminal.read_bytes()
        record = self.owner_record('alpha', 'alpha-worker').read_bytes()
        for prefix in [[], ['--owner', 'beta']]:
            for action in ['clear', 'compact', 'close', 'resume']:
                with self.subTest(prefix=prefix, action=action):
                    self.run_cli(*prefix, action, 'alpha-worker', ok=False)
                    self.assertEqual(self.terminal.read_bytes(), before)
                    self.assertEqual(self.owner_record('alpha', 'alpha-worker').read_bytes(), record)

    def test_legacy_records_are_not_adopted(self):
        self.run_cli('open', 'legacy')
        before = self.terminal.read_bytes()
        for action in ['clear', 'compact', 'close', 'resume']:
            self.run_cli('--owner', 'alpha', action, 'legacy', ok=False)
        self.assertEqual(self.terminal.read_bytes(), before)
        self.assertNotIn('legacy', self.run_cli('--owner', 'alpha', 'list'))
        self.assertTrue((self.state / 'legacy.session').exists())

    def test_duplicate_tmux_name_preserves_other_namespace(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        self.assertIn('duplicate session', self.run_cli('--owner', 'beta', 'open', 'worker', ok=False))
        self.run_cli('--owner', 'beta', 'open', 'beta-worker')
        beta_record = self.owner_record('beta', 'beta-worker').read_bytes()
        beta_sid = beta_record.decode().splitlines()[0]
        self.run_cli('--owner', 'alpha', 'close', 'worker')
        self.assertFalse(self.owner_record('alpha', 'worker').exists())
        self.assertEqual(self.owner_record('beta', 'beta-worker').read_bytes(), beta_record)
        self.assertEqual(list(self.terminal_state()['tabs']), [beta_sid])

    def test_owner_clear_and_compact_reach_only_owned_tab(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        sid = self.owner_record('alpha', 'worker').read_text().splitlines()[0]
        self.run_cli('--owner', 'alpha', 'clear', 'worker')
        self.run_cli('--owner', 'alpha', 'compact', 'worker', 'Keep evidence.')
        self.assertEqual(self.terminal_state()['tabs'][sid][-2:], ['/clear', '/compact Keep evidence.'])

    def test_default_does_not_inject_bypass(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        sid = self.owner_record('alpha', 'worker').read_text().splitlines()[0]
        command = self.terminal_state()['tabs'][sid][0]
        self.assertNotIn('permission-mode', command)
        self.assertNotIn('bypassPermissions', command)
        self.assertNotIn('--owner', command)

    def test_explicit_launch_permission_mode_is_passed(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker', self.project,
                     '--', '--permission-mode', 'bypassPermissions')
        sid = self.owner_record('alpha', 'worker').read_text().splitlines()[0]
        command = self.terminal_state()['tabs'][sid][0]
        self.assertNotIn('--model', command)
        self.assertIn('--permission-mode bypassPermissions', command)

    def test_resume_uses_same_owner_uuid_and_explicit_permissions(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        record = self.owner_record('alpha', 'worker').read_text().splitlines()
        sid, directory, uuid, _ = record
        self.close_externally(sid)
        project_key = ''.join(c if c.isascii() and c.isalnum() else '-' for c in directory)
        transcript = self.home / '.claude/projects' / project_key / f'{uuid}.jsonl'
        transcript.parent.mkdir(parents=True)
        transcript.write_text('fixture; never parsed\n')
        self.run_cli('--owner', 'alpha', 'resume', 'worker', '--', '--model', 'opus', '--permission-mode', 'bypassPermissions')
        updated = self.owner_record('alpha', 'worker').read_text().splitlines()
        self.assertEqual(updated[1:3], record[1:3])
        self.assertNotEqual(updated[0], sid)
        command = self.terminal_state()['tabs'][updated[0]][0]
        self.assertIn(f'--resume {uuid}', command)
        self.assertIn('--model opus', command)
        self.assertEqual(command.count('--model'), 1)
        self.assertIn('--permission-mode bypassPermissions', command)

    def test_owner_ids_are_case_insensitive(self):
        self.run_cli('--owner', 'AlPhA', 'open', 'worker')
        self.assertTrue(self.owner_record('alpha', 'worker').exists())
        self.assertIn('worker\topen', self.run_cli('--owner', 'ALPHA', 'list'))

    def test_reserved_windows_owner_names_have_distinct_safe_paths(self):
        for owner in ['con', 'nul', 'alpha', 'alpha.']:
            self.run_cli('--owner', owner, 'open', owner + '-worker')
            self.assertTrue(self.owner_record(owner, owner + '-worker').exists())
        self.assertEqual(len(self.terminal_state()['tabs']), 4)

    def test_invalid_and_duplicate_owners_fail_before_state_or_terminal(self):
        for owner in ['', '../alpha', 'a/b', '-alpha', 'two words', 'a;echo', 'a\nnext', 'a' * 65]:
            with self.subTest(owner=owner):
                self.assertIn('owner', self.run_cli('--owner', owner, 'list', ok=False))
                self.assertFalse(self.state.exists())
                self.assertFalse(self.terminal.exists())
        self.assertIn('duplicate', self.run_cli('--owner', 'alpha', '--owner', 'beta', 'list', ok=False))
        self.assertIn('owner', self.run_cli('--owner', ok=False))
        self.assertFalse(self.state.exists())

    def test_owner_boundaries_reject_symlinks(self):
        outside = self.home / 'outside'
        outside.mkdir()
        self.state.mkdir(parents=True)
        (self.state / 'owners').symlink_to(outside, target_is_directory=True)
        self.assertIn('symlink', self.run_cli('--owner', 'alpha', 'list', ok=False))
        self.assertEqual(list(outside.iterdir()), [])
        self.assertFalse(self.terminal.exists())
        (self.state / 'owners').unlink()
        (self.state / 'owners').mkdir()
        (self.state / 'owners/owner-alpha.state').symlink_to(outside, target_is_directory=True)
        self.assertIn('symlink', self.run_cli('--owner', 'alpha', 'list', ok=False))
        self.assertFalse(self.terminal.exists())

    def test_state_permissions_are_private(self):
        self.run_cli('--owner', 'alpha', 'open', 'worker')
        for path in [self.state, self.state / 'owners', self.state / 'owners/owner-alpha.state']:
            self.assertEqual(path.stat().st_mode & 0o777, 0o700)

    def test_scoped_launch_still_rejects_reserved_flags(self):
        for flag in ['--name=other', '--print', '--continue', '--resume', '--session-id']:
            with self.subTest(flag=flag):
                self.assertIn('reserved', self.run_cli('--owner', 'alpha', 'open', 'worker',
                                                      '--', flag, ok=False))
                self.assertFalse(self.state.exists())
                self.assertFalse(self.terminal.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
