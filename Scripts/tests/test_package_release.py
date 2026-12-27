"""What package_release.sh refuses, with a stand-in for the app."""
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]

COVERAGE_FLAGS = ['-fprofile-instr-generate', '-fcoverage-mapping']


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs macOS and its developer tools')
class CoverageInstrumentationTests(unittest.TestCase):
    def package(self, compiler_flags, *, marker=False, profile=False, update_key=False, extra=None):
        """Packages a stand-in app built with these flags. Returns the result and the output folder."""
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        base = Path(directory.name)
        contents = base / 'Stockbar.app/Contents'
        (contents / 'MacOS').mkdir(parents=True)
        info = {'CFBundleShortVersionString': '0.0.1'}
        if marker:
            info['StockbarPersonalRelease'] = True
        if update_key:
            info['StockbarPersonalUpdateKey'] = 'private-test'
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        if profile:
            (contents / 'embedded.provisionprofile').write_bytes(b'private fixture')
        if extra:
            (contents / 'data').write_bytes(extra)
        source = base / 'main.c'
        source.write_text('int main(void) { return 0; }\n')
        subprocess.run(['xcrun', 'clang', *compiler_flags, '-o', str(contents / 'MacOS/Stockbar'), str(source)],
                       check=True, capture_output=True, timeout=120)
        output = base / 'release'
        finished = subprocess.run(
            ['bash', str(REPO / 'script/package_release.sh'), '--build', '0.0.1',
             '--app', str(base / 'Stockbar.app'), '--output', str(output)],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
        return finished, output

    def test_an_app_built_with_coverage_counters_is_refused(self):
        finished, output = self.package(COVERAGE_FLAGS)
        self.assertEqual(finished.returncode, 1, finished.stderr)
        self.assertIn('Refusing to package: the app was built with test-coverage instrumentation.', finished.stderr)
        self.assertFalse(output.exists(), 'nothing may be written for a refused app')

    def test_private_marker_or_profile_is_refused_before_resigning(self):
        for flag in ('marker', 'profile', 'update_key'):
            with self.subTest(flag=flag):
                result, output = self.package([], **{flag: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('personal build or provisioning profile', result.stderr)
                self.assertFalse(output.exists())

    def test_email_is_refused_without_echoing_it(self):
        for domain, encoding in [('Gmail.com', 'utf-8'), ('GoogleMail.com', 'utf-16le')]:
            with self.subTest(encoding=encoding):
                result, output = self.package([], extra=('private-fixture@' + domain).encode(encoding))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('personal email address', result.stderr)
                self.assertNotIn('private-fixture', result.stderr + result.stdout)
                self.assertFalse(output.exists())

    def test_an_app_built_without_them_gets_past_that_check(self):
        finished, _ = self.package([])
        self.assertNotIn('test-coverage instrumentation', finished.stderr)
        # The stand-in has no frameworks, so the next check is the one that stops it.
        self.assertIn('Sparkle.framework is missing from the build', finished.stderr)

    # Good test: caught this: local paths with the account name in a public build (2026-12-19).
    def test_build_paths_are_refused_without_printing_the_account(self):
        for encoding in ('utf-8', 'utf-16le'):
            with self.subTest(encoding=encoding):
                path = '/Users/private-fixture/Stockbar/\0main.swift'.encode(encoding)
                result, output = self.package([], extra=path)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('build path', result.stderr)
                self.assertNotIn('private-fixture', result.stderr + result.stdout)
                self.assertFalse(output.exists())


if __name__ == '__main__':
    unittest.main()
