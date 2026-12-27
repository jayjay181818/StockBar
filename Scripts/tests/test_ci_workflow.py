"""Run CI's "already passed?" step offline with a stand-in for GitHub."""
import json
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = (REPO / '.github/workflows/ci.yml').read_text()
TREE = 'a' * 40
OURS, FORK = 1, 2


def step(name):
    section = WORKFLOW.split('    - name: ' + name + '\n', 1)[1].split('      run: |\n', 1)[1]
    return textwrap.dedent(re.match(r'(?:        .*\n|\n)+', section).group())


def job(name):
    return re.split(r'\n  (?=\w+:\n)', WORKFLOW.split(f'\n  {name}:\n', 1)[1], maxsplit=1)[0]


# Answers `gh api <path> --jq <filter>` from files; a missing file is an HTTP error.
GH = r'''
gh() {
  echo "$2" >> calls
  case "$2" in
    */git/commits/*) file=commit.json ;;
    */actions/artifacts\?name=tested-*) file=artifacts.json ;;
    */actions/runs/*) file="run-${2##*/}.json" ;;
    *) return 99 ;;
  esac
  if [[ ! -f "$file" ]]; then echo '{"message":"Server Error"}'; return 1; fi
  jq -r "$4" "$file"
}
'''


class LookupTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='stockbar-ci-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.write('commit.json', {'tree': {'sha': TREE}})
        self.artifacts(self.artifact(7))
        self.run_record(7)

    def write(self, name, value):
        (self.root / name).write_text(json.dumps(value))

    def artifacts(self, *items):
        self.write('artifacts.json', {'artifacts': list(items)})

    @staticmethod
    def artifact(run, head=OURS, expired=False):
        return {'expired': expired, 'workflow_run': {'id': run, 'repository_id': OURS, 'head_repository_id': head}}

    def run_record(self, run, path='.github/workflows/ci.yml', conclusion='success'):
        self.write(f'run-{run}.json', {'path': path, 'conclusion': conclusion})

    def lookup(self, event='push', attempt='1'):
        env = dict(
            PATH=os.environ['PATH'], GITHUB_REPOSITORY='offline/fixture', GITHUB_SHA='fixture',
            GITHUB_EVENT_NAME=event, GITHUB_RUN_ATTEMPT=attempt, GITHUB_SERVER_URL='https://example.org',
            GITHUB_OUTPUT='output', GITHUB_STEP_SUMMARY='summary',
        )
        script = GH + step('Look for a passing run of these exact files')
        proc = subprocess.run(['bash', '-eo', 'pipefail', '-c', script], cwd=self.root, env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return dict(line.split('=', 1) for line in (self.root / 'output').read_text().splitlines())

    def test_the_same_files_passing_before_skips_the_run(self):
        for event in ('push', 'pull_request'):
            with self.subTest(event):
                self.assertEqual(self.lookup(event), {'tree': TREE, 'passed': 'true'})
        self.assertIn('actions/runs/7', (self.root / 'summary').read_text())
        self.assertIn(f'repos/offline/fixture/actions/artifacts?name=tested-{TREE}&per_page=100',
                      (self.root / 'calls').read_text())

    def test_files_nobody_has_tested_get_a_full_run(self):
        self.artifacts()
        self.assertEqual(self.lookup(), {'tree': TREE, 'passed': 'false'})

    def test_a_note_from_a_fork_does_not_count(self):
        self.artifacts(self.artifact(7, head=FORK))
        self.assertEqual(self.lookup()['passed'], 'false')
        # A deleted fork has no repository left to compare.
        self.artifacts(self.artifact(7, head=None))
        self.assertEqual(self.lookup()['passed'], 'false')

    def test_only_a_successful_run_of_this_workflow_counts(self):
        for change in ({'conclusion': 'failure'}, {'conclusion': None}, {'path': '.github/workflows/other.yml'}):
            with self.subTest(change):
                self.run_record(7, **change)
                self.assertEqual(self.lookup()['passed'], 'false')

    def test_an_expired_note_does_not_count(self):
        self.artifacts(self.artifact(7, expired=True))
        self.assertEqual(self.lookup()['passed'], 'false')

    def test_a_later_note_is_used_when_the_first_does_not_count(self):
        self.artifacts(self.artifact(6), self.artifact(5, head=FORK), self.artifact(7))
        self.run_record(6, conclusion='cancelled')
        self.assertEqual(self.lookup()['passed'], 'true')

    def test_a_run_started_by_hand_or_repeated_is_a_full_run(self):
        self.assertEqual(self.lookup(event='workflow_dispatch'), {'tree': TREE, 'passed': 'false'})
        self.assertEqual(self.lookup(attempt='2'), {'tree': TREE, 'passed': 'false'})

    def test_every_github_error_means_a_full_run(self):
        for name in ('run-7.json', 'artifacts.json', 'commit.json'):
            with self.subTest(name):
                (self.root / name).unlink()
                self.assertEqual(self.lookup()['passed'], 'false')
        # Without the checksum there is nothing to record either.
        self.assertEqual(self.lookup()['tree'], '')


class JobTests(unittest.TestCase):
    """The conditions GitHub evaluates, which cannot run here."""

    def test_the_build_is_skipped_only_on_a_confirmed_pass(self):
        self.assertIn("    if: ${{ !cancelled() && needs.lookup.outputs.passed != 'true' }}\n", job('validate'))

    # Good test: caught this: a merge that cut jobs out of ci.yml (2026-12-27).
    def test_a_pass_is_recorded_only_after_every_validation_job(self):
        record = job('record')
        self.assertIn('    needs: [lookup, validate]\n', record)
        self.assertIn("    if: ${{ needs.validate.result == 'success' && needs.lookup.outputs.tree != '' }}\n", record)
        self.assertIn('        name: tested-${{ needs.lookup.outputs.tree }}\n', record)

    def test_there_is_no_other_job_the_record_could_miss(self):
        jobs = re.findall(r'^  (\w+):$', WORKFLOW.split('\njobs:\n', 1)[1], re.MULTILINE)
        self.assertEqual(jobs, ['lookup', 'validate', 'record'])


if __name__ == '__main__':
    unittest.main()
