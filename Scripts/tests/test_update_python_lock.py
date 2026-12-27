"""Run update_python_lock.sh offline with a stand-in for uv."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
REQUIREMENTS = '''# Stock data
yfinance==1.8.0
# yfinance==1.7.0 was the last to need this cap
pandas<4
Typing_Extensions==4.1.0 ; python_version < "3.11"
'''

# `uv pip compile -` answers with $NEWEST; compiling the lock copies the pins.
UV = '''#!/bin/bash
echo "$*" >> "$CALLS"
if [[ "$3" == - ]]; then cat > "$CALLS.input"; [[ -n "$NEWEST" ]] || exit 1; printf '%s\\n' "$NEWEST"; exit; fi
while [[ "$1" != --output-file ]]; do shift; done
grep == requirements.txt > "$2"
'''


class UpgradePinsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='stockbar-lock-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.resources = self.root / 'Stockbar/Resources'
        self.resources.mkdir(parents=True)
        (self.root / 'script').mkdir()
        shutil.copy(REPO / 'script/update_python_lock.sh', self.root / 'script')
        self.requirements = self.resources / 'requirements.txt'
        self.requirements.write_text(REQUIREMENTS)
        self.lock = self.resources / 'requirements.lock'
        self.lock.write_text('old lock\n')
        uv = self.root / 'bin/uv'
        uv.parent.mkdir()
        uv.write_text(UV)
        uv.chmod(0o755)

    def upgrade(self, *newest):
        env = dict(os.environ, PATH=f'{self.root}/bin:{os.environ["PATH"]}',
                   CALLS=str(self.root / 'calls'), NEWEST='\n'.join(newest))
        return subprocess.run(['bash', 'script/update_python_lock.sh', '--upgrade-pins'],
                              cwd=self.root, env=env, capture_output=True, text=True)

    def test_only_the_versions_of_exact_pins_change(self):
        result = self.upgrade('pandas==3.1.2', 'typing-extensions==4.2.0', 'yfinance==1.9.0')
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = REQUIREMENTS.replace('yfinance==1.8.0', 'yfinance==1.9.0').replace('4.1.0', '4.2.0')
        self.assertEqual(self.requirements.read_text(), expected)
        self.assertIn('yfinance==1.9.0', self.lock.read_text())

    def test_uv_may_raise_a_pin_but_not_lower_it_or_take_a_new_release(self):
        self.upgrade('typing-extensions==4.1.0', 'yfinance==1.8.0')
        asked = (self.root / 'calls.input').read_text()
        self.assertIn('\nyfinance>=1.8.0\n', asked)
        self.assertIn('\npandas<4\n', asked)
        for call in (self.root / 'calls').read_text().splitlines():
            self.assertIn('--exclude-newer 20', call)

    def test_nothing_changes_when_uv_finds_no_answer(self):
        self.assertNotEqual(self.upgrade().returncode, 0)
        self.assertEqual(self.requirements.read_text(), REQUIREMENTS)
        self.assertEqual(self.lock.read_text(), 'old lock\n')


if __name__ == '__main__':
    unittest.main()
