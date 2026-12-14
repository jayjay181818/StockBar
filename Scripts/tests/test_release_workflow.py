"""Run the publication steps offline with real Git pushes and a stand-in for GitHub."""
import base64
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = (REPO / '.github/workflows/release.yml').read_text()


def step(name):
    section = WORKFLOW.split('    - name: ' + name + '\n', 1)[1].split('      run: |\n', 1)[1]
    return textwrap.dedent(re.match(r'(?:        .*\n|\n)+', section).group())


# The workflow calls the actual feed CLI. Only the archive and Sparkle tools
# are replaced here. No release key, macOS SDK or network access is needed.
SIGN = r'''
set -eu
echo sign >> events
python3 Scripts/release_feed.py add --appcast build/feed/appcast.xml --channel "$CHANNEL" \
  --build "$BUILD" --version "$VERSION" --url "https://example.org/$BUILD.zip" --length 10 \
  --signature "$TEST_SIGNATURE" --minimum-system 15.4 --notes-file build/release/notes.md
test ! -f fail-signing
'''

# A second writer can advance the bare repository between signing and pushing.
STUBS = r'''
gh() {
  case "$1 $2" in
    "auth setup-git") ;;
    "release view") return 1 ;;
    "release create"|"release upload")
      echo "upload $3" >> events
      if [[ -f competing.xml ]]; then
        mv competing.xml writer/appcast.xml
        git -C writer commit -qam competing
        git -C writer push -q origin appcast
      fi ;;
    "release list"|"api --paginate") cat tags ;;
    "release delete")
      echo "delete $3" >> events
      if [[ -f delete-failed ]]; then
        if [[ -f already-removed ]]; then : > tags; fi
        return 1
      fi ;;
    *) return 99 ;;
  esac
}
sleep() { echo retry >> events; }
'''


class ReleaseWorkflowTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='stockbar-publish-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.remote = self.root / 'remote.git'
        # Isolate Git from the user's configuration, credentials and repository.
        self.env = dict(
            PATH=os.environ['PATH'], HOME=temp.name, GIT_CONFIG_NOSYSTEM='1',
            GIT_CONFIG_GLOBAL=os.devnull, GIT_ALLOW_PROTOCOL='file',
            GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0=f'url.{self.remote.as_uri()}.insteadOf',
            GIT_CONFIG_VALUE_0='https://github.com/offline/fixture.git',
            GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.org',
            GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.org',
            GITHUB_REPOSITORY='offline/fixture', GH_REPO='offline/fixture', GITHUB_SHA='fixture', SPARKLE_ED_PRIVATE_KEY='unused',
            TEST_SIGNATURE=base64.b64encode(bytes(64)).decode(), MODE='publish',
            CHANNEL='testing', BUILD='394.15', VERSION='3.9.5', RELEASE_TAG='testing-394.15',
            ASSET_NAME='Stockbar-394.15.zip', FEED_BRANCH='appcast',
        )
        (self.root / 'Scripts').symlink_to(REPO / 'Scripts')
        (self.root / 'script').mkdir()
        (self.root / 'script/sign_release.sh').write_text(SIGN)
        (self.root / 'build/release').mkdir(parents=True)
        (self.root / 'build/release/notes.md').write_text('Notes')
        (self.root / 'tags').write_text('testing-394.14\ntesting-394.15\ntesting-395.1\nv3.9.5\n')
        self.run_ok('git', 'init', '-q', '--bare', '--initial-branch=appcast', self.remote)
        self.run_ok('git', 'clone', '-q', self.remote, 'writer')

    def run_ok(self, *args):
        proc = subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.strip()

    def add(self, path, build):
        self.run_ok(sys.executable, REPO / 'Scripts/release_feed.py', 'add', '--appcast', path,
                    '--channel', 'testing' if '.' in build else 'stable', '--build', build, '--version', '3.9.5',
                    '--url', f'https://example.org/{build}.zip', '--length', '10', '--signature',
                    self.env['TEST_SIGNATURE'], '--minimum-system', '15.4', '--notes-file', 'build/release/notes.md')

    def seed(self, build):
        self.add('writer/appcast.xml', build)
        self.run_ok('git', '-C', 'writer', 'add', 'appcast.xml')
        self.run_ok('git', '-C', 'writer', 'commit', '-qm', 'initial')
        self.run_ok('git', '-C', 'writer', 'push', '-q', 'origin', 'appcast')
        return self.head()

    def head(self):
        return self.run_ok('git', '--git-dir', self.remote, 'rev-parse', 'appcast')

    def publish(self, success=True, cleanup_success=True):
        def run_step(name):
            return subprocess.run(['bash', '-eo', 'pipefail', '-c', STUBS + step(name)], cwd=self.root,
                                  env=self.env, capture_output=True, text=True, timeout=30)

        result = run_step('Sign the build and update the feed')
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if success and self.env['MODE'] == 'publish':
            cleanup = run_step('Remove superseded builds')
            self.assertEqual(cleanup.returncode == 0, cleanup_success, cleanup.stderr)
        return (self.root / 'events').read_text().splitlines()

    def test_first_publication_creates_the_feed(self):
        self.assertEqual(self.publish(), ['sign', 'upload testing-394.15', 'delete testing-394.14'])
        self.assertIn('394.15', self.run_ok('git', '--git-dir', self.remote, 'show', 'appcast:appcast.xml'))

    def test_missing_file_on_an_existing_branch_is_fatal(self):
        self.seed('394')
        self.run_ok('git', '-C', 'writer', 'rm', 'appcast.xml')
        self.run_ok('git', '-C', 'writer', 'commit', '-qm', 'broken')
        self.run_ok('git', '-C', 'writer', 'push', '-q', 'origin', 'appcast')
        before = self.head()
        (self.root / 'events').touch()
        self.assertEqual(self.publish(success=False), [])
        self.assertEqual(self.head(), before)

    def test_stable_won_before_upload(self):
        before = self.seed('395')
        self.assertEqual(self.publish(), ['sign', 'delete testing-394.14'])
        self.assertEqual(self.head(), before)

    def test_unchanged_retry_preserves_current_and_newer_releases(self):
        before = self.seed('394.15')
        self.assertEqual(self.publish(), ['sign', 'delete testing-394.14'])
        self.assertEqual(self.head(), before)

    def test_stable_upload_supersedes_only_older_testing_builds(self):
        self.seed('394.15')
        self.env.update(CHANNEL='stable', BUILD='395', RELEASE_TAG='v3.9.5', ASSET_NAME='Stockbar-3.9.5.zip')
        self.assertEqual(self.publish(), ['sign', 'upload v3.9.5', 'delete testing-394.14', 'delete testing-394.15'])
        xml = self.run_ok('git', '--git-dir', self.remote, 'show', 'appcast:appcast.xml')
        self.assertEqual([e.text for e in ET.fromstring(xml).findall('channel/item/{*}version')], ['395'])

    def test_stable_wins_during_upload_and_retry_becomes_a_no_op(self):
        self.seed('394')
        self.add('competing.xml', '395')
        self.assertEqual(self.publish(), ['sign', 'upload testing-394.15', 'retry', 'sign', 'delete testing-394.14'])
        self.assertEqual(self.head(), self.run_ok('git', '-C', 'writer', 'rev-parse', 'HEAD'))

    def test_conflict_keeps_newer_records_and_uploads_once(self):
        self.seed('394')
        self.add('competing.xml', '394.16')
        self.assertEqual(self.publish(), ['sign', 'upload testing-394.15', 'retry', 'sign', 'delete testing-394.14'])
        xml = self.run_ok('git', '--git-dir', self.remote, 'show', 'appcast:appcast.xml')
        self.assertEqual([e.text for e in ET.fromstring(xml).findall('channel/item/{*}version')], ['394.16', '394.15'])

    def test_signing_failure_even_on_a_superseded_build_is_fatal(self):
        before = self.seed('395')
        (self.root / 'fail-signing').touch()
        self.assertEqual(self.publish(success=False), ['sign'])
        self.assertEqual(self.head(), before)

    def test_rejection_without_a_competing_push_is_fatal(self):
        before = self.seed('394')
        hook = self.remote / 'hooks/pre-receive'
        hook.write_text('#!/bin/sh\nexit 1\n')
        hook.chmod(0o755)
        self.assertEqual(self.publish(success=False), ['sign', 'upload testing-394.15'])
        self.assertEqual(self.head(), before)

    def test_two_runs_can_remove_the_same_retired_build(self):
        self.seed('395')
        (self.root / 'delete-failed').touch()
        (self.root / 'already-removed').touch()
        self.assertEqual(self.publish(), ['sign', 'delete testing-394.14'])

    def test_cleanup_failure_is_fatal_if_the_release_or_tag_remains(self):
        self.seed('395')
        (self.root / 'delete-failed').touch()
        self.assertEqual(self.publish(cleanup_success=False), ['sign', 'delete testing-394.14'])
        (self.root / 'events').write_text('')
        (self.root / 'already-removed').touch()
        self.run_ok('git', '-C', 'writer', 'push', '-q', 'origin', 'HEAD:refs/tags/testing-394.14')
        self.assertEqual(self.publish(cleanup_success=False), ['sign', 'delete testing-394.14'])

    def test_dry_run_signs_without_uploading_pushing_or_cleaning(self):
        before = self.seed('394')
        self.env['MODE'] = 'dry-run'
        self.assertEqual(self.publish(), ['sign'])
        self.assertEqual(self.head(), before)


if __name__ == '__main__':
    unittest.main()
