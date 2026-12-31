"""Use only disposable fixtures. Never invoke a compiler, signing tool or real cleanup."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

gate = Path(__file__).resolve().with_name('build_gate.py')


class BuildGate(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        self.root = Path(fixture.name)
        for name in ('Sources', 'Checks', 'Build', 'Resources', 'bin'):
            (self.root/name).mkdir()
        (self.root/'Checks/build_gate.py').write_bytes(gate.read_bytes())
        (self.root/'Sources/main.swift').write_text('test')
        (self.root/'Checks/run-isolated.sh').write_text(
            'echo "$GLADE_REUSE" >> runs\necho test > Build/Quality/current/test\nexit "${RESULT:-0}"')
        (self.root/'build.sh').write_text('echo "$1" >> signed\n')
        for tool in ('du', 'xcrun', 'swiftc'):
            p = self.root/'bin'/tool
            p.write_text('#!/bin/sh\necho "${SIZE:-1}"\n' if tool=='du' else '#!/bin/sh\necho version\n')
            p.chmod(0o700)

    def invoke(self, *args, **kw):
        return subprocess.run([sys.executable, str(gate), *(args or ['quality'])],
            cwd=self.root, capture_output=True, text=True,
            env=dict(os.environ, PATH=str(self.root/'bin')+':/usr/bin:/bin', **kw))

    def test_reuse(self):
        for _ in range(2):
            self.assertEqual(self.invoke().returncode, 0)
        (self.root/'Sources/main.swift').write_text('changed')
        self.assertEqual(self.invoke(RESULT='1').returncode, 1)
        self.assertEqual(self.invoke().returncode, 0)
        (self.root/'Build/Quality/current/test').write_text('tamper')
        self.assertEqual(self.invoke().returncode, 0)
        self.assertEqual((self.root/'runs').read_text().splitlines(), ['0','1','0','0','0'])

    def test_lock_and_budget(self):
        fd=os.open(self.root/'Build',os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            self.assertIn('already running',self.invoke().stderr)
        finally:
            os.close(fd)
        self.assertIn('exceeds',self.invoke(SIZE='3000000').stderr)
        self.assertFalse((self.root/'runs').exists())
        self.assertEqual(self.invoke().returncode,0)

    def test_explicit_signed_modes_are_never_cached(self):
        for arg in ['--local-install','--universal2','--universal2']:
            self.assertEqual(self.invoke('development',arg).returncode,0)
        self.assertEqual((self.root/'signed').read_text().splitlines(),
                         ['--local-install','--universal2','--universal2'])

if __name__ == '__main__':
    unittest.main()
