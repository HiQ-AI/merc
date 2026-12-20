import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


POOL = Path(__file__).resolve().parents[1] / 'merc'


class Messages(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.env = dict(os.environ, HOME=home.name)
        self.state = Path(home.name) / '.local/state/merc/owners/owner-test.state'
        self.state.mkdir(parents=True)
        (self.state / '.lock').mkdir()

    def start(self, *args):
        return subprocess.Popen([POOL, '--owner', 'Test', 'msg', *args], env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def result(self, process, status=0):
        out, err = process.communicate(timeout=15)
        self.assertEqual(process.returncode, status, err)
        return json.loads(err if status else out)

    def test_concurrent_posts(self):
        writers = [self.start('post', '--from', str(i), '--to', 'all', 'a\nb') for i in range(16)]
        ids = {self.result(p)['id'] for p in writers}
        board = self.state / 'messages.jsonl'
        rows = list(map(json.loads, board.read_text().splitlines()))
        self.assertEqual(board.stat().st_mode & 0o777, 0o600)
        self.assertEqual([m['seq'] for m in rows], list(range(1, 17)))
        self.assertEqual({m['id'] for m in rows}, ids)
        self.assertEqual(self.result(self.start('inbox', '--for', 'c', '--after', '14'))['messages'], rows[-2:])
        self.assertEqual(self.result(self.start('log', '--limit', '1'))['messages'], rows[-1:])

    def test_ask_reply_timeout(self):
        ask = ('ask', '--from', 'w', '--to', 'c', '--timeout')
        pending = self.start(*ask, '10', 'go?')
        question = self.result(self.start('watch', '--for', 'c', '--timeout', '5'))['messages'][0]
        reply = self.result(self.start('reply', '--from', 'c', '--to-msg', question['id'], 'go'))
        self.assertEqual(reply['to'], 'w')
        answer = self.result(pending)
        self.assertEqual((answer['reply_id'], answer['body']), (reply['id'], 'go'))
        error = self.result(self.start(*ask, '1', 'again?'), 124)
        self.assertEqual((error['error'], error['ask_seq']), ('timeout', 3))

    def test_watch(self):
        watch = ('watch', '--for', 'c', '--timeout', '5', '--worker', 'x:0', '--worker', 'w')
        (self.state / 'sent-w.seq').write_text('0\n')
        pending = self.start(*watch)
        post = self.result(self.start('post', '--from', 'w', '--to', 'c', '--kind', 'info', 'progress'))
        bus = self.result(pending)
        self.assertEqual((bus['source'], bus['messages'][0]['id']), ('bus', post['id']))
        pending = self.start(*watch, '--after', str(post['seq']))
        subprocess.run([POOL, '--internal-stop', self.state, 'w'], check=True, env=self.env,
                       input='{"last_assistant_message":"finished"}', text=True)
        stop = self.result(pending)
        self.assertEqual((stop['source'], stop['events'][0]['last_assistant_message']), ('merc', 'finished'))


if __name__ == '__main__':
    unittest.main()
