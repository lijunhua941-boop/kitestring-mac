#!/usr/bin/env python3
"""The Enter check of zsh shell sessions, in a real interactive zsh on a PTY (isolated HOME).
Only harmless commands are typed: an interactive zsh runs what it is given."""
import fcntl
import os
import re
import struct
import termios
from pathlib import Path
import pty
import select
import shutil
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[2]
HOST = REPO / 'mac/.build/debug/vibe-host'


class ZshEnter(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vt-zsh-')
        self.home = Path(self.temp.name) / 'h'
        share = self.home / '.local/share/vibeterm'
        (share / 'bin').mkdir(parents=True)
        shutil.copy(HOST, share / 'bin/vibe-host')
        shutil.copytree(REPO / 'scripts/zsh', share / 'zsh')
        self.zdot = share / 'zsh'
        # The user's own startup files: each must still run, and an accept-line wrapper of theirs too.
        (self.home / '.zshenv').write_text('export USER_ZSHENV=1\n')
        (self.home / '.zprofile').write_text('export USER_ZPROFILE=1\n')
        (self.home / '.zlogin').write_text('export USER_ZLOGIN=1\n')
        (self.home / '.zshrc').write_text(
            'export USER_ZSHRC=1\nPS1="P> "\nPS2="C> "\n'
            'mine() { USER_WRAPPER=$((USER_WRAPPER+1)); zle .accept-line }\nzle -N accept-line mine\n')
        self.pid = None

    def tearDown(self):
        if self.pid:
            try: os.kill(self.pid, 9); os.waitpid(self.pid, 0)
            except OSError: pass
        self.temp.cleanup()

    def start(self, extra=None, cols=None):
        env = {'HOME': str(self.home), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'TERM': 'xterm-256color',
               'LANG': 'en_US.UTF-8', 'ZDOTDIR': str(self.zdot), 'VIBETERM_LANG': 'zh-Hans'}
        env.update(extra or {})
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execve('/bin/zsh', ['zsh', '-l', '-i'], env)
        if cols:
            fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack('HHHH', 24, cols, 0, 0))
        self.buf = b''
        self.wait_for(b'P> ')

    def read(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], 0.1)
            if r:
                try: self.buf += os.read(self.fd, 65536)
                except OSError: return

    def wait_for(self, needle, timeout=10):
        end = time.time() + timeout
        while needle not in self.buf and time.time() < end:
            self.read(0.2)
        self.assertIn(needle, self.buf, self.buf.decode(errors='replace')[-2000:])

    def send(self, text, until="P> "):
        self.buf = b''
        os.write(self.fd, text.encode())
        # Wait for the shell outcome, not a fixed sleep: helper cold starts can
        # exceed one second. The same bounded deadline still detects a hung hook.
        self.wait_for(until.encode(), timeout=10)
        return self.buf.decode(errors='replace')

    def test_tidies_holds_and_keeps_user_startup(self):
        self.start()
        out = self.send('echo ——version tidy。\r')
        self.assertIn('--version tidy', out)
        self.assertIn('已整理命令格式', out)
        # S-4: tidying that adds a shell operator (｜ → |) shows the tidied line and runs nothing;
        # Enter again on it runs it.
        out = self.send('echo ——version｜tr a-z A-Z。\r', until='再按一次回车')
        self.assertNotIn('--VERSION', out)
        self.assertIn('多了 shell 符号 |', out)
        out = self.send('\r')
        self.assertIn('--VERSION', out)
        # Held: not run, no continuation prompt, the line stays for editing.
        out = self.send('echo "held one\r', until='没有闭合')
        self.assertIn('没有闭合', out)
        self.assertNotIn('C> ', out)
        out = self.send('"\r')   # completes the quote: now valid
        self.assertIn('held one', out)
        # Enter again on the same held line runs it as it is (zsh continues the quote).
        self.send('echo "two\r', until='没有闭合')
        out = self.send('\r', until='C> ')
        self.assertIn('C> ', out)
        self.send('"\r')
        # A line that legitimately continues is left to zsh.
        out = self.send('for x in a b; do\r', until='C> ')
        self.assertIn('C> ', out)
        self.assertNotIn('Kitestring', out)
        self.send('echo item-$x; done\r')
        out = self.send('print -r -- "$USER_ZSHENV$USER_ZPROFILE$USER_ZSHRC$USER_ZLOGIN w=$USER_WRAPPER z=${ZDOTDIR-unset} h=$HISTFILE"\r')
        self.assertIn('1111', out)
        self.assertIn('z=unset', out)
        self.assertIn('h=%s/.zsh_history' % self.home, out)
        wrapper = int(out.split('w=')[-1].split()[0])
        self.assertGreaterEqual(wrapper, 5, 'the user\'s own accept-line wrapper must still run')
        # Quotes keep their contents: Chinese punctuation inside a string is not touched.
        out = self.send('echo "你好，世界。"\r')
        self.assertIn('你好，世界。', out)
        self.assertNotIn('已整理', out)

    def test_notices_in_the_session_language(self):
        # helper 0.14.0: the session's VIBETERM_LANG (the App's language) words the notices.
        self.start({'VIBETERM_LANG': 'en'})
        out = self.send('echo ——version tidy。\r')
        self.assertIn('Kitestring: Command cleaned up: ', out)
        out = self.send('echo ——version｜tr a-z A-Z。\r', until='press Return again')
        self.assertIn('the cleanup added the shell symbols |. The command didn’t run.', out)
        self.send('\r')
        out = self.send('echo "held one\r', until='is not closed')
        self.assertIn('Kitestring: A quote " is not closed. The command didn’t run.', out)
        self.assertNotRegex(out, '[\u4e00-\u9fff]')
        self.send('"\r')
        os.kill(self.pid, 9); os.waitpid(self.pid, 0); self.pid = None
        self.start({'VIBETERM_LANG': 'es'})
        out = self.send('echo "uno\r', until='Falta cerrar')
        self.assertIn('Kitestring: Falta cerrar una comilla ". El comando no se ejecutó.', out)

    def test_narrow_screen_notice_on_its_own_line(self):
        # A phone-width terminal: the corrected line wraps; the notice must not land inside it.
        self.start(cols=40)
        out = self.send('echo ——VERSION 。\r', until='P> ')
        plain = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', out).replace('\r', '')
        lines = [l for l in plain.split('\n') if l.strip()]
        notice = [i for i, l in enumerate(lines) if '已整理命令格式' in l]
        result = [i for i, l in enumerate(lines) if l.strip() == '--VERSION']
        self.assertEqual(len(notice), 1, plain)
        self.assertTrue(lines[notice[0]].startswith('Kitestring：'), plain)
        self.assertTrue(result and result[0] > notice[0], plain)
        self.assertNotIn('VERSION', ''.join(lines[notice[0]:]).replace('--VERSION', ''), plain)

    def test_falls_through_without_helper(self):
        (self.zdot.parent / 'bin/vibe-host').unlink()
        self.start()
        out = self.send('echo "a\r', until='C> ')
        self.assertIn('C> ', out)   # ordinary zsh
        self.send('"\r')

    def test_user_zdotdir(self):
        other = self.home / 'conf'
        other.mkdir()
        (other / '.zshrc').write_text('PS1="P> "\nexport FROM_OTHER=1\n')
        self.start({'VIBETERM_USER_ZDOTDIR': str(other)})
        out = self.send('print -r -- "o=$FROM_OTHER z=$ZDOTDIR"\r')
        self.assertIn('o=1 z=%s' % other, out)


if __name__ == '__main__':
    unittest.main(verbosity=2)
