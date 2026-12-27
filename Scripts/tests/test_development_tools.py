"""Exercise command side effects and failure propagation without Xcode or app data."""
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('agent_docs', REPO / 'Scripts/validate_agent_docs.py')
docs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(docs)


class DevelopmentToolsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='stockbar-tools-')
        self.root = Path(self.temp.name)
        for name in ('script', 'Scripts', 'bin'):
            (self.root / name).mkdir()
        for name in ('develop.sh', 'build_and_run.sh'):
            shutil.copy2(REPO / 'script' / name, self.root / 'script' / name)
        self.calls = self.root / 'calls'
        self.env = dict(os.environ, PATH=str(self.root / 'bin') + ':' + os.environ['PATH'],
                        TEST_CALLS=str(self.calls), STOCKBAR_LOG_DIR=str(self.root / 'logs'),
                        STOCKBAR_DERIVED_DATA=str(self.root / 'derived'))
        self.stub('xcodebuild', 'printf "%s\\n" "$@" >> "$TEST_CALLS"\nexit "${TEST_XCODE_EXIT:-0}"')
        self.stub('pgrep', 'exit "${TEST_APP_RUNNING:-1}"')
        self.stub('pkill', 'echo UNEXPECTED_KILL >> "$TEST_CALLS"\nexit 99')

    def tearDown(self):
        self.temp.cleanup()

    def stub(self, name, body):
        p = self.root / 'bin' / name
        p.write_text('#!/bin/bash\n' + body + '\n')
        p.chmod(0o755)

    def run_tool(self, *args, script='develop.sh'):
        return subprocess.run(['bash', str(self.root / 'script' / script), *args],
                              env=self.env, capture_output=True, text=True)

    def test_build_only_passes_consistent_flags(self):
        result = self.run_tool('build')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls.read_text().splitlines()
        self.assertEqual(calls[0], 'build')
        self.assertIn('Debug', calls)
        self.assertIn('CODE_SIGNING_ALLOWED=NO', calls)
        self.assertNotIn('UNEXPECTED_KILL', calls)

    def test_a_release_build_is_compiled_as_shipped_unless_told_otherwise(self):
        self.env.pop('STOCKBAR_RELEASE_COMPILATION_MODE', None)
        self.assertEqual(self.run_tool('build-release').returncode, 0)
        self.assertNotIn('SWIFT_COMPILATION_MODE', self.calls.read_text())
        self.env['STOCKBAR_RELEASE_COMPILATION_MODE'] = 'singlefile'
        self.assertEqual(self.run_tool('build-release').returncode, 0)
        self.assertIn('SWIFT_COMPILATION_MODE=singlefile', self.calls.read_text().splitlines())

    def test_test_filter_and_failure_exit_are_preserved(self):
        self.env['TEST_XCODE_EXIT'] = '42'
        result = self.run_tool('test', 'StockbarTests/ExampleTests/testExample')
        self.assertEqual(result.returncode, 42)
        self.assertIn('-only-testing:StockbarTests/ExampleTests/testExample', self.calls.read_text())
        self.assertIn('Full log:', result.stderr)

    def test_system_log_collection_is_off_locally_on_in_ci_and_can_be_chosen(self):
        self.env.pop('STOCKBAR_TEST_DIAGNOSTICS', None)
        for name, change, expected in [('local', {'CI': ''}, 'never'), ('CI', {'CI': 'true'}, 'on-failure'),
                                       ('chosen', {'CI': '', 'STOCKBAR_TEST_DIAGNOSTICS': 'on-failure'}, 'on-failure')]:
            for args in (('test',), ('test', 'StockbarTests/ExampleTests')):
                with self.subTest(name, args=args):
                    self.calls.unlink(missing_ok=True)
                    self.env.update(change)
                    self.run_tool(*args)
                    calls = self.calls.read_text().splitlines()
                    self.assertEqual(calls[calls.index('-collect-test-diagnostics') + 1], expected)
        # It is a testing option only.
        self.calls.unlink()
        self.assertEqual(self.run_tool('build').returncode, 0)
        self.assertNotIn('-collect-test-diagnostics', self.calls.read_text())

    def test_failure_reports_early_error_hidden_by_build_tail(self):
        self.stub('xcodebuild', 'echo "Example.swift:1: error: fixture failure"\nfor i in {1..100}; do echo "compile progress"; done\nexit 65')
        result = self.run_tool('build')
        self.assertEqual(result.returncode, 65)
        self.assertIn('error: fixture failure', result.stderr)
        self.assertLess(len(result.stderr.splitlines()), 25)

    def full_run(self, xcode_exit, results):
        """`develop.sh test` with a stand-in for the result bundle's reader."""
        shutil.copy2(REPO / 'Scripts/xctest_summary.py', self.root / 'Scripts')
        (self.root / 'results.json').write_text(results)
        self.stub('xcrun', f'cat "{self.root}/results.json"')
        self.env.update(TEST_XCODE_EXIT=str(xcode_exit), CI='')
        self.env.pop('STOCKBAR_TEST_WORKERS', None)
        return self.run_tool('test')

    @staticmethod
    def bundle(*cases):
        return json.dumps({'testNodes': [{'nodeType': 'Test Plan', 'children': [
            {'nodeType': 'Test Suite', 'name': 'ExampleTests', 'children': list(cases)}]}]})

    PASSED = {'nodeType': 'Test Case', 'nodeIdentifier': 'ExampleTests/testGood()', 'result': 'Passed'}

    def test_a_full_run_uses_several_processes_and_a_filtered_one_does_not(self):
        result = self.full_run(0, self.bundle(self.PASSED))
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls.read_text().splitlines()
        self.assertEqual(calls[calls.index('-parallel-testing-enabled') + 1], 'YES')
        self.assertEqual(calls[calls.index('-parallel-testing-worker-count') + 1], '4')
        log = next((self.root / 'logs').glob('test.*')).read_text()
        self.assertIn('Executed 1 tests, with 0 failures', log)

        self.calls.unlink()
        self.assertEqual(self.run_tool('test', 'StockbarTests/ExampleTests').returncode, 0)
        self.assertNotIn('-parallel-testing-enabled', self.calls.read_text())

    def test_ci_and_one_worker_run_one_class_after_another(self):
        for change in ({'CI': 'true'}, {'CI': '', 'STOCKBAR_TEST_WORKERS': '1'}):
            with self.subTest(change):
                self.env.pop('STOCKBAR_TEST_WORKERS', None)
                self.env.update(change)
                self.calls.unlink(missing_ok=True)
                self.assertEqual(self.run_tool('test').returncode, 0)
                self.assertNotIn('-parallel-testing-enabled', self.calls.read_text())

    def test_a_failed_full_run_says_why_and_keeps_the_exit_code(self):
        failed = {'nodeType': 'Test Case', 'nodeIdentifier': 'ExampleTests/testBad()', 'result': 'Failed', 'children': [
            {'nodeType': 'Failure Message', 'name': 'XCTAssertEqual failed: left is not right',
             'sourceLocation': {'filePath': '/src/ExampleTests.swift', 'lineNumber': 7}},
            {'nodeType': 'Failure Message', 'name': 'Crash: no place is known'}]}
        result = self.full_run(65, self.bundle(self.PASSED, failed))
        self.assertEqual(result.returncode, 65)
        self.assertIn('/src/ExampleTests.swift:7: error: ExampleTests/testBad() : XCTAssertEqual failed: left is not right',
                      result.stderr)
        self.assertIn('XCTest: error: ExampleTests/testBad() : Crash: no place is known', result.stderr)
        self.assertIn('Executed 2 tests, with 1 failures', result.stderr)

    def test_a_full_run_without_results_never_passes(self):
        for results in ('', '{"testNodes": []}'):
            with self.subTest(results):
                self.assertEqual(self.full_run(0, results).returncode, 1)
        # A build that fails leaves no results; its own exit code is the one to report.
        self.assertEqual(self.full_run(65, '').returncode, 65)

    def test_invalid_input_has_no_build_side_effect(self):
        for args in [('unknown',), ('test', '-bad'), ('build', 'unexpected'), ('acceptance',)]:
            result = self.run_tool(*args)
            self.assertEqual(result.returncode, 64, result.stderr)
        self.assertFalse(self.calls.exists())

    def test_tooling_tests_use_the_parallel_runner_and_keep_its_exit_code(self):
        self.stub('python-stub', 'printf "%s\\n" "$*" >> "$TEST_CALLS"\nexit 3')
        self.env['PYTHON'] = str(self.root / 'bin/python-stub')
        self.assertEqual(self.run_tool('tooling-tests').returncode, 3)
        self.assertEqual(self.calls.read_text(), '-B Scripts/run_tooling_tests.py\n')

    def test_checks_stop_at_first_failure(self):
        self.stub('swiftlint', 'echo FIRST_FAILURE\nexit 23')
        (self.root / 'Scripts/validate_entitlements.sh').write_text('echo UNEXPECTED_NEXT_GATE >> "$TEST_CALLS"\n')
        result = self.run_tool('checks')
        self.assertEqual(result.returncode, 23)
        self.assertIn('FIRST_FAILURE', result.stderr)
        self.assertFalse(self.calls.exists())

    def test_run_respects_derived_data_override_without_launching_missing_bundle(self):
        result = self.run_tool('run', script='build_and_run.sh')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Expected app bundle was not produced', result.stderr)
        self.assertIn(str(self.root / 'derived'), self.calls.read_text().splitlines())

    def test_run_refuses_existing_app_without_killing_or_building(self):
        self.env['TEST_APP_RUNNING'] = '0'
        result = self.run_tool('run', script='build_and_run.sh')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('already running', result.stderr)
        self.assertFalse(self.calls.exists())

    def test_process_probe_errors_prevent_launch(self):
        self.env['TEST_APP_RUNNING'] = '2'
        result = self.run_tool('run', script='build_and_run.sh')
        self.assertEqual(result.returncode, 2)
        self.assertFalse(self.calls.exists())

    def test_run_help_and_unknown_mode_do_not_build(self):
        self.assertEqual(self.run_tool('--help', script='build_and_run.sh').returncode, 0)
        self.assertEqual(self.run_tool('invalid', script='build_and_run.sh').returncode, 64)
        self.assertFalse(self.calls.exists())


class DocumentationValidationTests(unittest.TestCase):
    def test_missing_links_and_duplicate_names_fail_but_size_is_advisory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'AGENTS.md').write_text('[missing](missing.md)\n' + 'x' * 4500)
            (root / 'DATA_AGENTS.md').write_text('duplicate')
            (root / 'build').mkdir()
            (root / 'build/STALE_AGENTS.md').write_text('[bad](no.md)')
            errors, warnings, count, _ = docs.validate(root)
            self.assertEqual(count, 2)
            self.assertEqual(len(errors), 2)
            self.assertEqual(len(warnings), 1)
            (root / 'missing.md').write_text('reference')
            (root / 'DATA_AGENTS.md').unlink()
            errors, warnings, _, _ = docs.validate(root)
            self.assertFalse(errors)
            self.assertTrue(warnings)


class RawSurfaceInvariantTests(unittest.TestCase):
    """Check 10 of validate_invariants.sh, run on made-up view files."""

    def run_validator(self, view_lines, design_lines=()):
        with tempfile.TemporaryDirectory(prefix='stockbar-invariants-') as directory:
            root = Path(directory)
            (root / 'Scripts').mkdir()
            shutil.copy2(REPO / 'Scripts/validate_invariants.sh', root / 'Scripts/validate_invariants.sh')
            (root / 'Stockbar/Views').mkdir(parents=True)
            (root / 'Stockbar/Views/Made.swift').write_text('\n'.join(view_lines) + '\n')
            (root / 'Stockbar/Views/StockbarDesign.swift').write_text('\n'.join(design_lines) + '\n')
            (root / 'StockbarTests').mkdir()
            (root / 'StockbarTests/MadeTests.swift').write_text('\n')
            (root / 'Stockbar.xcodeproj').mkdir()
            (root / 'Stockbar.xcodeproj/project.pbxproj').write_text(
                'PBXFileSystemSynchronizedBuildFileExceptionSet\nMadeTests.swift in Sources\n')
            return subprocess.run(['bash', 'Scripts/validate_invariants.sh'], cwd=root,
                                  capture_output=True, text=True)

    def test_each_direct_use_of_a_raw_fill_fails(self):
        direct_uses = [
            '        .background(Color.gray.opacity(0.1))',
            '        .background(Color(NSColor.controlBackgroundColor))',
            '        .background(Color(.windowBackgroundColor).opacity(0.7))',
            '        .background(Color(NSColor.textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))',
            '        .background(.regularMaterial, in: Capsule())',
            '        .background(.ultraThinMaterial)',
            '        .background(StockbarPalette.panelFill)',
            '        .background(StockbarPalette.subtleFill)',
            '        .background(Color.orange.opacity(0.1))',
            '        .background(tint.opacity(0.14), in: Capsule())',
            '        .background(isSelected ? Color.accentColor.opacity(0.15) : .clear)',
            '        .background(Color.white)',
            '            .fill(Color.gray.opacity(0.3))',
        ]
        for line in direct_uses:
            with self.subTest(line=line):
                result = self.run_validator([line])
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('Surface drawn from a raw colour or material', result.stdout)
                self.assertIn(line.strip(), result.stdout)

    def test_named_surfaces_allowed_lines_and_the_design_file_pass(self):
        result = self.run_validator(
            [
                '        .stockbarCard()',
                '        .stockbarSurface(.inset, tint: .orange)',
                '        .foregroundColor(Color.red.opacity(0.5))',
                '        .background(Color.white) // stockbar-surface-allow: the exported image page',
            ],
            design_lines=['        .background(tint.opacity(0.14), in: Capsule())'],
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Invariant validation passed', result.stdout)

    def test_an_allow_comment_needs_a_reason(self):
        result = self.run_validator(['        .background(Color.white) // stockbar-surface-allow:'])
        self.assertEqual(result.returncode, 1, result.stdout)


class NotificationCenterInvariantTests(unittest.TestCase):
    """Check 11 of validate_invariants.sh, run on made-up app and test files."""

    WRAPPER = 'Stockbar/Utilities/StockbarNotificationCenter.swift'

    def run_validator(self, files):
        with tempfile.TemporaryDirectory(prefix='stockbar-invariants-') as directory:
            root = Path(directory)
            (root / 'Scripts').mkdir()
            shutil.copy2(REPO / 'Scripts/validate_invariants.sh', root / 'Scripts/validate_invariants.sh')
            for folder in ('Stockbar/Utilities', 'Stockbar/Services', 'StockbarTests'):
                (root / folder).mkdir(parents=True)
            (root / 'StockbarTests/MadeTests.swift').write_text('\n')
            for path, text in files.items():
                (root / path).write_text(text + '\n')
            (root / 'Stockbar.xcodeproj').mkdir()
            (root / 'Stockbar.xcodeproj/project.pbxproj').write_text(
                'PBXFileSystemSynchronizedBuildFileExceptionSet\nMadeTests.swift in Sources\n')
            return subprocess.run(['bash', 'Scripts/validate_invariants.sh'], cwd=root,
                                  capture_output=True, text=True)

    def test_the_system_centre_named_anywhere_but_the_wrapper_fails(self):
        cases = {
            'Stockbar/Services/Made.swift': '        let center = UNUserNotificationCenter.current()',
            'Stockbar/Utilities/Made.swift': '/// Nothing here reaches `UNUserNotificationCenter`.',
            'StockbarTests/MadeTests.swift': '            return UNUserNotificationCenter.current()',
            'StockbarTests/StockbarNotificationCenter.swift': 'UNUserNotificationCenter.current()',
        }
        for path, line in cases.items():
            with self.subTest(path=path):
                result = self.run_validator({path: line})
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('UNUserNotificationCenter named outside', result.stdout)
                self.assertIn(f'{path}:1:', result.stdout)

    def test_the_wrapper_may_name_it_and_the_seam_passes(self):
        result = self.run_validator({
            self.WRAPPER: '        try await UNUserNotificationCenter.current().add(request)',
            'Stockbar/Services/Made.swift': '        try await center.add(request)  // any StockbarNotificationCentering',
        })
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Invariant validation passed', result.stdout)


if __name__ == '__main__':
    unittest.main()
