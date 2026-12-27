"""Offline fixtures only. No Apple tools, credentials, signing, builds or network."""
import base64
import contextlib
import datetime
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / "script/package_personal.py"
SPEC = importlib.util.spec_from_file_location("package_personal", SCRIPT)
personal = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(personal)
TEAM = "A123456789"
BUNDLE = "com.example.personal"
CLAIMS = {personal.APP_ID: "B123456789." + BUNDLE, personal.TEAM_ID: TEAM}
CERT = b"synthetic cert"
HASH = hashlib.sha1(CERT).hexdigest().upper()
IDENTITY = f'  1) {HASH} "Developer ID Application: Fixture ({TEAM})"\n'.encode()
NOW = datetime.datetime(2026, 1, 1)


class PersonalPackaging(unittest.TestCase):
    def setUp(self):
        guard = mock.patch.object(subprocess, "run", side_effect=AssertionError("Unexpected subprocess"))
        self.process = guard.start()
        self.addCleanup(guard.stop)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name).resolve()
        self.source = self.work / "sample.provisionprofile"
        self.source.write_bytes(b"fixture")
        self.source.chmod(0o600)
        self.argv = ["--acknowledge-private-signature", "--team-id", TEAM, "--bundle-id", BUNDLE,
                     "--profile", str(self.source), "--build", "396.2", "--notary-profile", "stockbar",
                     "--output", str(self.work)]
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(personal.sys, "platform", "darwin"), \
                mock.patch.object(os, "geteuid", return_value=501):
            self.args = personal.options(self.argv)
        self.profile = dict(TeamIdentifier=[TEAM], Platform=["OSX"], ProvisionsAllDevices=True,
                            CreationDate=NOW - datetime.timedelta(days=1),
                            ExpirationDate=NOW + datetime.timedelta(days=1),
                            ApplicationIdentifierPrefix=["B123456789"], DeveloperCertificates=[CERT],
                            Entitlements=dict(CLAIMS, unrelated=True))

    def test_cli_rejects_ci_missing_acknowledgement_and_untrusted_options(self):
        for key in ("CI", "GITHUB_ACTIONS", "GITHUB_RUN_ID", "JENKINS_URL"):
            with self.subTest(key=key), mock.patch.dict(os.environ, {key: "false"}, clear=True):
                with self.assertRaisesRegex(personal.Refusal, "CI environments"):
                    personal.options(self.argv + ["--preflight"])
        with self.assertRaises(personal.Refusal):
            personal.options(self.argv[1:])
        with self.assertRaisesRegex(personal.Refusal, "^Invalid arguments"):
            personal.options(self.argv + ["--apple-id", "fixture@example.invalid"])
        self.process.assert_not_called()

    def test_preflight_verifies_issuer_and_stops_before_build(self):
        self.profile.update(CreationDate=datetime.datetime(2000, 1, 1),
                            ExpirationDate=datetime.datetime(2100, 1, 1))
        issuer = b"CN=Apple iPhone OS Provisioning Profile Signing\nO=Apple Inc.\n"

        def local_check(label, tool, *args, **kwargs):
            if tool == "/bin/df":
                return b"/dev/disk1 /"
            if tool == "/usr/bin/getconf":
                return os.fsencode(self.work)
            if tool == personal.XCRUN and args[0] == "--find":
                return b"fixture"
            if tool == personal.SECURITY and args[0] == "find-certificate":
                return b"fixture roots"
            if tool == personal.OPENSSL and args[0] == "smime":
                self.assertIn("-verify", args)
                self.assertIn("-CAfile", args)
                self.assertNotIn("-noverify", args)
                args[args.index("-signer") + 1].write_bytes(b"-----BEGIN CERTIFICATE-----")
                return plistlib.dumps(self.profile)
            if tool == personal.OPENSSL and args[0] == "x509":
                if "-checkend" in args:
                    return b"OU=A123456789\n1.2.840.113635.100.6.1.13: critical"
                return issuer
            if tool == personal.SECURITY and args[0] == "find-identity":
                return IDENTITY
            self.fail("Unexpected preflight command")

        result = io.StringIO()
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(os, "umask"), \
                mock.patch.object(personal.sys, "platform", "darwin"), mock.patch.object(os, "geteuid", return_value=501), \
                mock.patch.object(personal, "private_path", return_value=self.source), \
                mock.patch.object(personal, "run", side_effect=local_check), contextlib.redirect_stdout(result):
            argv = self.argv[:7] + ["--preflight"]
            personal.main(argv)
            self.assertIn("Local preflight passed", result.getvalue())
            self.assertNotIn("Fixture", result.getvalue())
            issuer = b"CN=Mac OS X Provisioning Profile Signing\nO=Apple Inc.\n"
            personal.main(argv)
            for issuer in (b"CN=Unrelated Signing\nO=Apple Inc.\n",
                           b"CN=Mac OS X Provisioning Profile Signing\nO=Unrelated\n",
                           b"CN=Apple Unrelated Provisioning Profile Signing\nO=Apple Inc.\n"):
                with self.assertRaisesRegex(personal.Refusal, "Unexpected profile signer"):
                    personal.main(argv)
        self.assertEqual(list(self.work.iterdir()), [self.source])
        self.process.assert_not_called()

    def test_private_inputs(self):
        self.source.chmod(0o644)
        with self.assertRaises(personal.Refusal):
            personal.private_path(self.source)
        link = self.work / "link"
        link.symlink_to(self.source)
        with self.assertRaises(personal.Refusal):
            personal.private_path(link)
        (self.work / ".git").mkdir()
        with self.assertRaises(personal.Refusal):
            personal.private_path(self.work, directory=True)
        self.process.assert_not_called()

    def test_profile_authorises_only_two_claims(self):
        self.assertEqual(personal.check_profile(self.profile, self.args, NOW), CLAIMS)
        for change in [
            dict(Platform=["iOS"]), dict(TeamIdentifier=["B123456789"]), dict(ExpirationDate=NOW),
            dict(CreationDate=NOW + datetime.timedelta(seconds=1)), dict(ProvisionedDevices=[]),
            dict(ProvisionsAllDevices=False), dict(ApplicationIdentifierPrefix=[TEAM]),
            dict(DeveloperCertificates=[]), dict(DeveloperCertificates=[b"redacted@GMAIL.com"]),
            *[dict(Entitlements={**CLAIMS, key: value}) for key, value in [
                (personal.APP_ID, "B123456789.*"), (personal.APP_ID, TEAM + ".com.stockbar"),
                (personal.TEAM_ID, "B123456789"), ("get-task-allow", True)]],
        ]:
            with self.subTest(keys=list(change)), self.assertRaises(personal.Refusal):
                personal.check_profile({**self.profile, **change}, self.args, NOW)

    def test_identity_must_match_profile_team_and_certificate_type(self):
        for listing in (b"", IDENTITY.replace(HASH.encode(), b"0" * 40),
                        IDENTITY.replace(TEAM.encode(), b"B123456789"),
                        IDENTITY.replace(b"Developer ID Application", b"Apple Development")):
            with self.assertRaises(personal.Refusal):
                personal.select_identity(self.profile, self.args, listing)
        with mock.patch.object(personal, "run", return_value=b"OU=A123456789\n") as check:
            with self.assertRaises(personal.Refusal):
                personal.select_identity(self.profile, self.args, IDENTITY)
            check.return_value += b"1.2.840.113635.100.6.1.13: critical"
            self.assertEqual(personal.select_identity(self.profile, self.args, IDENTITY), HASH)
            self.args.identity_sha1 = "F" * 40
            with self.assertRaises(personal.Refusal):
                personal.select_identity(self.profile, self.args, IDENTITY)

    def test_privacy_and_external_symlinks(self):
        app = self.work / "Stockbar.app"
        app.mkdir()
        path = app / "binary"
        path.write_bytes("fixture@GoogleMail.com".encode("utf-16le"))
        with self.assertRaisesRegex(personal.Refusal, "^Gmail address detected"):
            personal.scan_bundle(app)
        path.write_bytes(b"clean")
        (app / "external").symlink_to("../sample.provisionprofile")
        with self.assertRaises(personal.Refusal):
            personal.scan_bundle(app)

    # Good test: caught this: local paths with the account name in a private build (2026-12-19).
    def test_source_paths_are_rejected_without_revealing_the_account(self):
        app = self.work / "Stockbar.app"
        app.mkdir()
        binary = app / "Stockbar"
        for encoding in ("utf-8", "utf-16le", "utf-32be"):
            with self.subTest(encoding=encoding):
                binary.write_bytes("/Users/private-fixture/Stockbar/\0main.swift".encode(encoding))
                with self.assertRaisesRegex(personal.Refusal, "build path") as failure:
                    personal.scan_bundle(app)
                self.assertNotIn("private-fixture", str(failure.exception))
        # The app includes a pattern for redacting paths from logs.
        binary.write_bytes(rb"/Users/(?!Shared/)[^/]+")
        personal.scan_bundle(app)

    def test_diagnostics_never_relay_child_output(self):
        self.process.side_effect = None
        self.process.return_value = subprocess.CompletedProcess([], 1, IDENTITY, IDENTITY)
        with self.assertRaisesRegex(personal.Refusal, "^Signing failed.$"):
            personal.run("Signing", "synthetic")

    def fake_tool(self, command, **kwargs):
        tool, *args = command
        out = err = b""
        if tool == personal.DITTO:
            if "-c" in args:
                app, archive = args[-2:]
                with zipfile.ZipFile(archive, "w") as package:
                    for path in app.rglob("*"):
                        package.write(path, path.relative_to(app.parent))
            elif "-x" in args:
                with zipfile.ZipFile(args[-2]) as package:
                    package.extractall(args[-1])
            else:
                app = args[-1]
                (app / "Contents").mkdir(parents=True)
                info = dict(CFBundleIdentifier=BUNDLE, CFBundleExecutable="Stockbar", CFBundlePackageType="APPL",
                            SUFeedURL="public", StockbarExperimentalFeedURL="public", SUEnableAutomaticChecks=True)
                (app / personal.INFO).write_bytes(plistlib.dumps(info))
                base = app / "Contents/Frameworks/Sparkle.framework/Versions/Current"
                for item in ("XPCServices/Installer.xpc", "XPCServices/Downloader.xpc", "Autoupdate", "Updater.app"):
                    (base / item).mkdir(parents=True)
        elif tool == personal.CODESIGN and "-dvvv" in args:
            self.assertIn("--xml", args)
            err = b"flags=0x10000(runtime)\nTimestamp=fixture\nTeamIdentifier=" + TEAM.encode() + b"\n"
            if args[-1].name == "Stockbar.app":
                out = plistlib.dumps(CLAIMS)
            elif self.unsafe:
                out = plistlib.dumps({"com.apple.security.cs.disable-library-validation": True})
        elif tool == personal.XCRUN and "notarytool" in args:
            out = json.dumps({"status": self.status}).encode()
        elif "--acceptance-preflight" in args:
            env = kwargs["env"]
            root, run = env["STOCKBAR_ACCEPTANCE_ROOT"], env["STOCKBAR_ACCEPTANCE_RUN_ID"]
            self.assertEqual(env["STOCKBAR_DISABLE_LIVE_PROVIDERS"], "1")
            out = json.dumps(dict(root=root, runID=run, bundleIdentifier=BUNDLE,
                                  liveProviderRequestsAllowed=self.live,
                                  keychainService="fixture.acceptance." + run,
                                  resolvedWritablePaths=[root + "/cache"])).encode()
        elif tool not in (personal.CODESIGN, personal.XCRUN, "/usr/bin/xcodebuild",
                          "/usr/bin/size", "/usr/sbin/spctl"):
            self.fail("Unexpected packaging tool")
        return subprocess.CompletedProcess(command, 0, out, err)

    def package(self, status="Accepted", unsafe=False, live=False):
        self.status, self.unsafe, self.live = status, unsafe, live
        self.process.side_effect = self.fake_tool
        with contextlib.redirect_stdout(io.StringIO()):
            return personal.package(self.args, self.work, self.source, HASH, CLAIMS, self.work / "private.zip")

    def test_preflight_accepts_only_an_alias_of_the_isolated_directory(self):
        alias = self.work / "short"
        actual = self.work / "actual"
        actual.mkdir()
        alias.symlink_to(actual, target_is_directory=True)

        def report(_label, *_cmd, env, **_opts):
            run_id = env["STOCKBAR_ACCEPTANCE_RUN_ID"]
            return json.dumps(dict(root=str(reported), runID=run_id, bundleIdentifier=BUNDLE,
                                   liveProviderRequestsAllowed=False,
                                   keychainService="fixture.acceptance." + run_id,
                                   resolvedWritablePaths=[env["STOCKBAR_ACCEPTANCE_ROOT"] + "/cache"])).encode()

        with mock.patch.object(personal, "run", side_effect=report):
            reported = alias / "run"
            personal.smoke(actual / "Stockbar.app", actual, BUNDLE)
            other = self.work / "other"
            other.mkdir()
            with self.assertRaisesRegex(personal.Refusal, "isolated startup"):
                personal.smoke(other / "Stockbar.app", other, BUNDLE)

    def test_verified_archive_only(self):
        self.assertIsNone(self.package())
        calls = [call.args[0] for call in self.process.call_args_list]
        self.assertIn("CODE_SIGNING_ALLOWED=NO", calls[0])
        signing = [cmd for cmd in calls if "--sign" in cmd]
        self.assertEqual([cmd[-1].name for cmd in signing],
                         ["Installer.xpc", "Downloader.xpc", "Autoupdate", "Updater.app",
                          "Sparkle.framework", "Stockbar.app"])
        for cmd in signing:
            self.assertNotIn("--preserve-metadata=entitlements", cmd)
            self.assertIn("--timestamp", cmd)
            self.assertIn("runtime", cmd)
            self.assertIn(HASH, cmd)
        self.assertEqual(plistlib.loads(signing[-1][-2].read_bytes()), CLAIMS)
        submit, = [cmd for cmd in calls if "notarytool" in cmd]
        self.assertEqual(submit[4:], ("--wait", "--keychain-profile", "stockbar", "--output-format", "json"))
        self.assertEqual([cmd[2] for cmd in calls if "stapler" in cmd], ["staple", "validate", "validate"])
        self.assertIn("--acceptance-preflight", calls[-1])
        with zipfile.ZipFile(self.work / "private.zip") as archive:
            info = plistlib.loads(archive.read("Stockbar.app/" + personal.INFO))
            self.assertIs(info["StockbarPersonalRelease"], True)
            self.assertIs(info["SUEnableAutomaticChecks"], False)
            self.assertFalse(any(k.endswith("FeedURL") for k in info))
            self.assertEqual(archive.read("Stockbar.app/" + personal.PROFILE), b"fixture")

    def test_notarisation_must_be_accepted(self):
        with self.assertRaisesRegex(personal.Refusal, "did not accept"):
            self.package(status="Invalid")
        self.assertFalse((self.work / "private.zip").exists())

    def test_unsafe_helper_blocks_submission(self):
        with self.assertRaisesRegex(personal.Refusal, "Unsafe signing"):
            self.package(unsafe=True)
        self.assertFalse(any("notarytool" in c.args[0] for c in self.process.call_args_list))

    def test_bad_launch_blocks_output(self):
        with self.assertRaisesRegex(personal.Refusal, "isolated startup"):
            self.package(live=True)
        self.assertFalse((self.work / "private.zip").exists())

    def test_icloud_is_explicit_and_refuses_ambiguous_build_numbers(self):
        self.assertFalse(self.args.icloud_updates)
        self.assertIsNone(self.args.update_key)
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(personal.sys, "platform", "darwin"), \
                mock.patch.object(os, "geteuid", return_value=501):
            self.assertTrue(personal.options(self.argv + ["--icloud-updates"]).icloud_updates)
            for invalid in [["--initialize-update-key"], ["--icloud-updates", "--build", "396.03"],
                            ["--icloud-updates", "--build", "1234567890"]]:
                with self.assertRaises(personal.Refusal):
                    personal.options(self.argv + invalid)

    def test_key_is_never_created_implicitly_or_loaded_from_public_account(self):
        key = base64.b64encode(bytes(range(32)))
        with mock.patch.object(personal, "run", return_value=key) as run:
            self.assertEqual(personal.update_key(self.work, False), key.decode())
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[-3:], ("--account", "stockbar-private-updates", "-p"))

    def test_cloud_release_has_its_own_key_and_no_public_feed(self):
        self.args.icloud_updates = True
        key = base64.b64encode(bytes(range(32))).decode()
        with mock.patch.object(personal, "update_key", return_value=key):
            self.package()
        with zipfile.ZipFile(self.work / "private.zip") as archive:
            info = plistlib.loads(archive.read("Stockbar.app/" + personal.INFO))
            self.assertEqual(info[personal.UPDATE_KEY], key)
            self.assertNotIn("SUPublicEDKey", info)
            self.assertIs(info["SUEnableAutomaticChecks"], False)
            self.assertFalse(any(k.endswith("FeedURL") for k in info))

    def test_delivery_signs_the_build_and_verified_archive_digest(self):
        archive = self.work / "private.zip"
        self.args.icloud_updates = True
        self.source.write_bytes(b"fixture" * 100_000)
        key = base64.b64encode(bytes(range(32))).decode()
        with mock.patch.object(personal, "update_key", return_value=key):
            digest = self.package()
        expected_digest = hashlib.sha256(archive.read_bytes()).digest()
        self.assertEqual(digest, expected_digest)
        signature = bytes(range(64))
        with mock.patch.object(personal, "run", return_value=base64.b64encode(signature)) as run:
            personal.publish(self.args, self.work, CLAIMS, archive, digest)
            signing, compile_command, delivery = run.call_args_list
            self.assertEqual(signing.args[2:5], ("--account", "stockbar-private-updates", "-p"))
            self.assertIn("swiftc", compile_command.args)
            expected = signature + b"Stockbar-Personal-v1\n396.2\n" + expected_digest
            self.assertEqual(delivery.args[-2].read_bytes(), expected)
            self.assertEqual(delivery.args[-1], archive)
