#!/usr/bin/env python3
"""End-to-end tests for merc bus (controller-to-controller system bus)."""
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
MERC = ROOT / 'merc'


class BusTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='merc-bus-')
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.env = {
            'HOME': str(self.home),
            'PATH': '/opt/homebrew/bin:/usr/bin:/bin',
        }

    def run_cli(self, *args, ok=True, timeout=15):
        res = subprocess.run(
            ['/bin/bash', str(MERC), *map(str, args)],
            cwd=self.home,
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

    def test_bus_validation_and_lifecycle(self):
        # Reject --owner, reserved name 'all', and ask --to all
        self.assertIn('does not take --owner', self.run_cli('--owner', 'o1', 'bus', 'peers', ok=False).stderr)
        self.assertIn('all', self.run_cli('bus', 'register', 'all', ok=False).stderr)
        self.run_cli('bus', 'ask', '--from', 'a', '--to', 'all', 'nope', ok=False)
        self.run_cli('bus', 'watch', '--for', 'a', '--all', ok=False)
        self.run_cli('bus', 'watch', '--for', 'a', '--worker', 'w1:0', ok=False)

        # Register peers and verify table + json output
        self.run_cli('bus', 'register', 'atuo', '--project', '/tmp/ws', '--role', 'commander', '--host', 'antigravity', '--session-id', 'sid-1')
        self.run_cli('bus', 'register', 'relic-lead', '--project', '/tmp/relic', '--role', 'relic', '--host', 'claude')
        peers_json = json.loads(self.run_cli('bus', 'peers', '--json').stdout)
        names = {p['name']: p for p in peers_json['peers']}
        self.assertEqual(set(names.keys()), {'atuo', 'relic-lead'})
        self.assertEqual(names['atuo']['state'], 'idle')
        self.assertEqual(names['atuo']['host'], 'antigravity')
        self.assertIn('relic-lead', self.run_cli('bus', 'peers').stdout)

        # watch marks peer online, wakes on post, then returns to idle
        watcher = subprocess.Popen(
            ['/bin/bash', str(MERC), 'bus', 'watch', '--for', 'relic-lead', '--after', '0', '--timeout', '10'],
            cwd=self.home, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        time.sleep(0.5)
        online = json.loads(self.run_cli('bus', 'peers', '--json').stdout)
        relic_state = {p['name']: p['state'] for p in online['peers']}['relic-lead']
        self.assertEqual(relic_state, 'online')

        self.run_cli('bus', 'post', '--from', 'atuo', '--to', 'relic-lead', 'hello relic')
        out, err = watcher.communicate(timeout=10)
        self.assertEqual(watcher.returncode, 0, out + err)
        ev = json.loads(out)
        self.assertEqual(ev['source'], 'bus')
        self.assertEqual(ev['owner'], 'bus')
        self.assertEqual(ev['messages'][0]['body'], 'hello relic')

        time.sleep(0.2)
        after = json.loads(self.run_cli('bus', 'peers', '--json').stdout)
        self.assertEqual({p['name']: p['state'] for p in after['peers']}['relic-lead'], 'idle')

        # ask -> top shows pending ask -> reply completes ask
        asker = subprocess.Popen(
            ['/bin/bash', str(MERC), 'bus', 'ask', '--from', 'atuo', '--to', 'relic-lead', '--timeout', '10', 'need relic status?'],
            cwd=self.home, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        time.sleep(0.5)
        top_out = self.run_cli('top', '--once').stdout
        self.assertIn('Controller Bus:', top_out)
        self.assertIn('relic-lead', top_out)
        self.assertIn('need relic status?', top_out)

        inbox = json.loads(self.run_cli('bus', 'inbox', '--for', 'relic-lead', '--after', '1').stdout)
        ask_id = inbox['messages'][0]['id']
        self.run_cli('bus', 'reply', '--from', 'relic-lead', '--to-msg', ask_id, 'ready to deploy')
        a_out, a_err = asker.communicate(timeout=10)
        self.assertEqual(asker.returncode, 0, a_out + a_err)
        self.assertEqual(json.loads(a_out)['body'], 'ready to deploy')

        # watch --since-now skips old messages and catches fresh one
        w2 = subprocess.Popen(
            ['/bin/bash', str(MERC), 'bus', 'watch', '--for', 'atuo', '--since-now', '--timeout', '10'],
            cwd=self.home, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        time.sleep(0.6)
        self.run_cli('bus', 'post', '--from', 'relic-lead', '--to', 'atuo', 'fresh ping')
        o2, e2 = w2.communicate(timeout=10)
        self.assertEqual(w2.returncode, 0, o2 + e2)
        self.assertEqual(json.loads(o2)['messages'][0]['body'], 'fresh ping')

        # log returns all messages
        log_out = json.loads(self.run_cli('bus', 'log', '--limit', '10').stdout)
        self.assertEqual(len(log_out['messages']), 4)

        # unregister cleans up peer
        self.run_cli('bus', 'unregister', 'relic-lead')
        self.run_cli('bus', 'unregister', 'relic-lead', ok=False)
        remaining = json.loads(self.run_cli('bus', 'peers', '--json').stdout)['peers']
        self.assertEqual([p['name'] for p in remaining], ['atuo'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
