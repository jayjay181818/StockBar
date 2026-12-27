"""The parallel runner must never report success for a test that did not run or pass."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

RUNNER = Path(__file__).resolve().parents[1] / 'run_tooling_tests.py'

PASSING = '''
import unittest
class Good(unittest.TestCase):
    def test_one(self): pass
    def test_two(self): pass
'''


class RunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='stockbar runner ')
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def write(self, name, text):
        (self.folder / name).write_text(text)

    def run_tests(self, *args):
        return subprocess.run([sys.executable, '-B', str(RUNNER), '--jobs', '2', '--tests', str(self.folder), *args],
                              capture_output=True, text=True, timeout=60)

    def test_every_discovered_test_runs(self):
        self.write('test_good.py', PASSING)
        self.write('test_more.py', PASSING.replace('Good', 'More'))
        self.write('helper.py', 'raise SystemExit("not a test file")')
        result = self.run_tests()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Ran 4 tests', result.stdout)

    def test_one_failure_fails_the_run_and_is_named_with_its_output(self):
        self.write('test_good.py', PASSING)
        self.write('test_bad.py', 'import unittest\nclass Bad(unittest.TestCase):\n'
                                  '    def test_it(self): self.assertEqual("left", "right")\n')
        result = self.run_tests()
        self.assertEqual(result.returncode, 1)
        self.assertIn("'left' != 'right'", result.stderr)
        self.assertEqual(result.stderr.splitlines()[-2:], ['1 of 3 tests failed:', '  test_bad.Bad.test_it'])

    def test_a_test_that_ends_its_process_is_a_failure(self):
        self.write('test_exit.py', 'import os, unittest\nclass Exits(unittest.TestCase):\n'
                                   '    def test_it(self): os._exit(0)\n')
        result = self.run_tests()
        self.assertEqual(result.returncode, 1)
        self.assertIn('test_exit.Exits.test_it', result.stderr)

    def test_a_file_that_cannot_be_loaded_fails_the_run(self):
        self.write('test_good.py', PASSING)
        self.write('test_broken.py', 'import a_module_that_does_not_exist')
        result = self.run_tests()
        self.assertEqual(result.returncode, 1)
        self.assertIn('a_module_that_does_not_exist', result.stderr)

    def test_finding_no_tests_is_a_failure(self):
        self.assertEqual(self.run_tests().returncode, 1)


if __name__ == '__main__':
    unittest.main()
