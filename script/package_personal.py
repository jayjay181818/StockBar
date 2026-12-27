"""Local Developer ID packaging for Stockbar. See package_personal.sh --help."""
import argparse
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[1]
APP_ID = "com.apple.application-identifier"
TEAM_ID = "com.apple.developer.team-identifier"
MARKER = "StockbarPersonalRelease"
UPDATE_KEY = "StockbarPersonalUpdateKey"
UPDATE_ACCOUNT = "stockbar-private-updates"
PROFILE = "Contents/embedded.provisionprofile"
INFO = "Contents/Info.plist"
BINARY = "Contents/MacOS/Stockbar"
SECURITY = "/usr/bin/security"
OPENSSL = "/usr/bin/openssl"
CODESIGN = "/usr/bin/codesign"
XCRUN = "/usr/bin/xcrun"
DITTO = "/usr/bin/ditto"
CI_KEYS = {
    "CI", "CONTINUOUS_INTEGRATION", "GITHUB_ACTIONS", "GITHUB_RUN_ID", "GITHUB_WORKFLOW",
    "GITHUB_WORKSPACE", "RUNNER_ENVIRONMENT", "RUNNER_TEMP", "GITLAB_CI", "JENKINS_URL",
    "BUILD_BUILDID", "TF_BUILD", "CIRCLECI", "BUILDKITE", "TRAVIS", "TEAMCITY_VERSION",
    "BITRISE_BUILD_NUMBER", "CODEBUILD_BUILD_ID", "CI_XCODE_PROJECT", "CI_WORKFLOW",
    "GITHUB_RUN_NUMBER", "GITHUB_JOB", "GITHUB_REPOSITORY", "CI_BUILD_ID", "CI_JOB_ID",
}


class Refusal(Exception):
    """Only fixed, non-identifying diagnostics may reach the terminal."""


def require(condition, message):
    if not condition:
        raise Refusal(message)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default includes untrusted arguments, including accidental credentials.
        raise Refusal("Invalid arguments. See --help.")


def options(argv):
    parser = Parser(
        prog="bash script/package_personal.sh", allow_abbrev=False,
        description="Mac-local only. The signature and embedded profile identify the owner. "
                    "Keep the ZIP private. Never upload to GitHub.",
        epilog="Preflight checks local tools, provisioning and signing identity only. "
               "Packaging also requires --build, --output and --notary-profile. It uses "
               "Apple timestamping and notarisation, then verifies and smoke-tests the ZIP. "
               "No credentials, account names or signing names on the command line.")
    parser.add_argument("--acknowledge-private-signature", action="store_true", required=True,
                        help="I understand this private build identifies its owner.")
    parser.add_argument("--preflight", action="store_true", help="No build, signing or submission.")
    parser.add_argument("--profile", required=True, type=Path,
                        help="Absolute path to a private macOS Developer ID profile (chmod 600).")
    parser.add_argument("--team-id", required=True, help="Expected 10-character Apple team ID.")
    parser.add_argument("--identity-sha1", help="Optional exact certificate fingerprint if ambiguous.")
    parser.add_argument("--bundle-id", default="com.stockbar", help="Registered ID (default com.stockbar).")
    parser.add_argument("--notary-profile", help="Existing local notarytool Keychain profile name.")
    parser.add_argument("--build", help="One to three numeric components, e.g. 396.1.")
    parser.add_argument("--version", help="Optional display version. Defaults to the project version.")
    parser.add_argument("--output", type=Path,
                        help="Existing absolute private directory (chmod 700). Writes "
                             "Stockbar-Personal-BUILD.zip without overwriting.")
    parser.add_argument("--icloud-updates", action="store_true",
                        help="Publish the verified private update to your unshared iCloud Drive folder.")
    parser.add_argument("--initialize-update-key", action="store_true",
                        help="First private iCloud release only. Set up the dedicated local update key.")
    args = parser.parse_args(argv)
    args.update_key = None
    require(not args.initialize_update_key or (args.icloud_updates and not args.preflight),
            "Initialize the update key only for the first iCloud release.")
    require(not CI_KEYS.intersection(os.environ), "CI environments are forbidden.")
    require(sys.platform == "darwin" and os.geteuid() != 0, "Run locally as a normal Mac user.")
    require(re.fullmatch(r"[A-Z0-9]{10}", args.team_id), "Invalid team ID.")
    require(re.fullmatch(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+", args.bundle_id)
            and len(args.bundle_id) <= 255, "Invalid bundle ID.")
    if args.identity_sha1 is not None:
        require(re.fullmatch(r"[a-fA-F0-9]{40}", args.identity_sha1), "Invalid fingerprint.")
        args.identity_sha1 = args.identity_sha1.upper()
    if not args.preflight:
        require(args.output and args.build and args.notary_profile,
                "Packaging requires --build, --output and --notary-profile.")
    if args.build is not None:
        require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", args.build), "Invalid build number.")
    if args.icloud_updates and args.build:
        require(all(len(p) <= 9 and str(int(p)) == p for p in args.build.split(".")),
                "Use canonical numeric build components without leading zeros.")
    if args.version is not None:
        require(re.fullmatch(r"[0-9][A-Za-z0-9. ()+_-]{0,63}", args.version), "Invalid version.")
    if args.notary_profile is not None:
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._ -]{0,127}", args.notary_profile),
                "Use a local Keychain profile name only.")
    return args


def run(label, *command, data=None, env=None, timeout=120):
    # Never relay child stdout/stderr, exception text, command lines or paths.
    result = subprocess.run(command, input=data if data is not None else b"",
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=timeout, env=env)
    require(result.returncode == 0, label + " failed.")
    return result.stdout


def private_path(path, directory=False):
    require(path.is_absolute() and not path.is_symlink(), "Use absolute, non-symlink paths.")
    require(path.exists(), "Profile and output directory must already exist.")
    path = path.resolve(strict=True)
    info = path.stat()
    kind = stat.S_ISDIR(info.st_mode) if directory else (
        stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 0 < info.st_size <= 16 * 1024**2)
    require(kind and info.st_uid == os.geteuid() and not info.st_mode & 0o077,
            "Use an owner-only profile (600) and private output directory (700).")
    parents = [path, *path.parents] if directory else path.parents
    require(not any(p.samefile(ROOT) or (p / ".git").exists() or
                    p.name in {"CloudStorage", "Mobile Documents"} for p in parents),
            "Keep private files outside repositories and cloud storage.")
    require(run("Local volume check", "/bin/df", "-P", path).splitlines()[-1].startswith(b"/dev/disk"),
            "Use a local disk.")
    return path


def privacy(data):
    # Include UTF-16/32 strings and the separate directory entries in Mach-O debug maps.
    data = data.replace(b"\0", b"")
    require(not re.search(rb"@(?:gmail|googlemail)\.com", data, re.I),
            "Gmail address detected. Refusing private packaging.")
    require(os.fsencode(ROOT) + b"/" not in data
            and not re.search(rb"/Users/(?!Shared/)[\w.\x80-\xff-][\w. \x80-\xff-]*/", data),
            "Local build path detected. Refusing private packaging.")


def check_profile(profile, args, now):
    team = args.team_id
    require(profile.get("Platform") == ["OSX"] and profile.get("ProvisionsAllDevices") is True
            and "ProvisionedDevices" not in profile, "Expected a macOS Developer ID profile.")
    require(profile.get("TeamIdentifier") == [team], "Profile team mismatch.")
    require(profile["CreationDate"] <= now < profile["ExpirationDate"],
            "Profile expired or not yet valid.")
    allowed = profile["Entitlements"]
    require(allowed.get(TEAM_ID) == team and not allowed.get("get-task-allow")
            and not allowed.get("com.apple.security.get-task-allow"), "Invalid distribution entitlements.")
    # Older teams can have an App ID prefix different from the team ID.
    prefixes = profile["ApplicationIdentifierPrefix"]
    require(isinstance(prefixes, list) and len(prefixes) == 1 and re.fullmatch(r"[A-Z0-9]{10}", prefixes[0]),
            "Invalid App ID prefix.")
    app_id = prefixes[0] + "." + args.bundle_id
    require(allowed.get(APP_ID) == app_id, "Profile must authorise this explicit macOS App ID.")
    certs = profile.get("DeveloperCertificates")
    require(isinstance(certs, list) and certs and all(isinstance(c, bytes) and c for c in certs),
            "Missing profile signing certificates.")
    for cert in certs:
        privacy(cert)
    return {APP_ID: app_id, TEAM_ID: team}


def read_profile(path, work):
    # Verify the attached CMS content against only the system Apple roots.
    # A successful plist decode alone does not authenticate the issuer.
    roots = work / "roots.pem"
    roots.write_bytes(run("Apple roots", SECURITY, "find-certificate", "-a", "-p", "-c",
                          "Apple Root CA", "/System/Library/Keychains/SystemRootCertificates.keychain"))
    empty = work / "empty"
    empty.mkdir()
    signer = work / "signer.pem"
    content = run("Profile CMS verification", OPENSSL, "smime", "-verify", "-binary", "-inform", "DER",
                  "-purpose", "any", "-CAfile", roots, "-CApath", empty, "-signer", signer, "-in", path)
    require(signer.read_bytes().count(b"BEGIN CERTIFICATE") == 1, "Ambiguous profile signer.")
    subject = run("Profile issuer check", OPENSSL, "x509", "-in", signer, "-noout",
                  "-subject", "-nameopt", "sep_multiline,sname")
    # Apple's macOS profile signer uses the historical "Mac OS X" name.
    require(re.search(rb"(?m)^\s*CN\s*=\s*(?:Mac OS X|Apple iPhone OS) Provisioning Profile Signing\s*$", subject)
            and re.search(rb"(?m)^\s*O\s*=\s*Apple Inc\.\s*$", subject), "Unexpected profile signer.")
    privacy(content)
    decoded = plistlib.loads(content)
    privacy(plistlib.dumps(decoded, fmt=plistlib.FMT_BINARY))
    return decoded


def select_identity(profile, args, listing):
    # codesign accepts the SHA-1 certificate selector. Never pass a partial name.
    found = set(re.findall(rb'(?m)^\s*\d+\) ([A-Fa-f0-9]{40}) "Developer ID Application: '
                           rb'[^"\r\n]+ \(' + args.team_id.encode() + rb'\)"\s*$', listing))
    hashes = {h.decode().upper() for h in found}
    matches = {hashlib.sha1(c).hexdigest().upper(): c for c in profile["DeveloperCertificates"]}
    hashes.intersection_update(matches)
    if args.identity_sha1:
        hashes.intersection_update({args.identity_sha1})
    require(len(hashes) == 1, "Need one valid profile-matched Developer ID Application identity. "
                              "Use --identity-sha1 if ambiguous.")
    fingerprint = hashes.pop()
    cert = run("Developer ID certificate", OPENSSL, "x509", "-inform", "DER", "-noout", "-checkend", "0",
               "-subject", "-nameopt", "sep_multiline,sname", "-text", data=matches[fingerprint])
    require(re.search(rb"(?m)^\s*OU\s*=\s*" + args.team_id.encode() + rb"\s*$", cert)
            and b"1.2.840.113635.100.6.1.13:" in cert, "Wrong certificate team or signing purpose.")
    return fingerprint


def prepare(app, args, profile):
    path = app / INFO
    info = plistlib.loads(path.read_bytes())
    require(info["CFBundleIdentifier"] == args.bundle_id and info["CFBundleExecutable"] == "Stockbar"
            and info["CFBundlePackageType"] == "APPL", "Unexpected Release product.")
    require(b"__llvm_prf" not in run("Coverage check", "/usr/bin/size", "-m", app / BINARY),
            "Coverage instrumentation in Release product.")
    for key in list(info):
        if key.endswith("FeedURL"):
            del info[key]
    info.update(CFBundleVersion=args.build, StockbarPersonalRelease=True, SUEnableAutomaticChecks=False)
    info.pop(UPDATE_KEY, None)
    if args.update_key:
        require(info.get("SUPublicEDKey") != args.update_key, "Use a separate private update identity.")
        info[UPDATE_KEY] = args.update_key
    info.pop("SUPublicEDKey", None)
    if args.version:
        info["CFBundleShortVersionString"] = args.version
    path.write_bytes(plistlib.dumps(info))
    with (app / PROFILE).open("xb") as handle:
        handle.write(profile.read_bytes())


def targets(app):
    framework = app / "Contents/Frameworks/Sparkle.framework"
    current = framework / "Versions/Current"
    for name in ("XPCServices/Installer.xpc", "XPCServices/Downloader.xpc", "Autoupdate", "Updater.app"):
        target = current / name
        require(target.exists(), "Incomplete Sparkle framework.")
        yield target
    yield framework
    yield app


def scan_bundle(app):
    require(app.is_dir() and not app.is_symlink(), "Invalid app directory.")
    for path in app.rglob("*"):
        privacy(os.fsencode(path.name))
        if path.is_symlink():
            link = os.readlink(path)
            privacy(os.fsencode(link))
            require(not os.path.isabs(link) and app in path.resolve(strict=True).parents,
                    "Unexpected external bundle symlink.")
        elif not path.is_dir():
            require(path.is_file() and path.stat().st_nlink == 1, "Unexpected bundle entry.")
            privacy(path.read_bytes())


def sign(app, identity, entitlement_file):
    for target in targets(app):
        flags = []
        if target == app:
            flags = ["--entitlements", entitlement_file]
        # Private builds never run Sparkle. Do not carry an upstream
        # helper's application identifier into our team's signature.
        run("Developer ID signing", CODESIGN, "--force", "--sign", identity,
            "--timestamp", "--options", "runtime", *flags, target)


def verify(app, args, identity, profile, entitlements):
    scan_bundle(app)
    info = plistlib.loads((app / INFO).read_bytes())
    require(info.get(MARKER) is True and info.get("SUEnableAutomaticChecks") is False
            and not any(k.endswith("FeedURL") for k in info)
            and info.get(UPDATE_KEY) == args.update_key and "SUPublicEDKey" not in info
            and info.get("CFBundleIdentifier") == args.bundle_id and info.get("CFBundleVersion") == args.build
            and (app / PROFILE).read_bytes() == profile.read_bytes(), "Personal bundle verification failed.")
    run("Deep signature verification", CODESIGN, "--verify", "--deep", "--strict", app)
    requirement = ('=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
                   'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                   f'and certificate leaf = H"{identity}"')
    for target in targets(app):
        run("Developer ID verification", CODESIGN, "--verify", "--strict", "-R", requirement, target)
        # codesign writes metadata to stderr, extracted XML only to stdout.
        details = subprocess.run([CODESIGN, "-dvvv", "--entitlements", "-", "--xml", target], capture_output=True,
                                 stdin=subprocess.DEVNULL, timeout=30)
        require(details.returncode == 0 and re.search(rb"\bflags=0x[0-9a-f]+\([^)]*\bruntime\b", details.stderr, re.I)
                and re.search(rb"(?m)^Timestamp=.+$", details.stderr)
                and b"TeamIdentifier=" + args.team_id.encode() in details.stderr.splitlines(),
                "Missing hardened runtime, secure timestamp or team.")
        actual = plistlib.loads(details.stdout) if details.stdout else {}
        require(not actual.get("com.apple.security.cs.disable-library-validation")
                and not actual.get("com.apple.security.get-task-allow")
                and not actual.get("get-task-allow"), "Unsafe signing entitlement.")
        expected = entitlements if target == app else {}
        require(actual == expected, "Signed entitlements mismatch.")


def archive(app, path):
    run("ZIP creation", DITTO, "-c", "-k", "--norsrc", "--keepParent", app, path)
    with zipfile.ZipFile(path) as package:
        for item in package.infolist():
            privacy(item.filename.encode())
            privacy(package.read(item))


def smoke(app, work, bundle_id):
    root = work / "run"
    root.mkdir(mode=0o700)
    run_id = "personal-" + uuid.uuid4().hex
    environment = dict(os.environ, STOCKBAR_ACCEPTANCE_ROOT=str(root), STOCKBAR_ACCEPTANCE_RUN_ID=run_id,
                       STOCKBAR_DISABLE_LIVE_PROVIDERS="1")
    report = json.loads(run("Archive launch", app / BINARY, "--acceptance-preflight",
                            env=environment, timeout=60))
    paths = report["resolvedWritablePaths"]
    # Foundation can report /var for the same directory Python resolved
    # under /private/var. Compare the directories, then verify every child.
    reported_root = Path(report["root"])
    require(report["runID"] == run_id and reported_root.is_absolute() and reported_root.samefile(root)
            and report["bundleIdentifier"] == bundle_id and report["liveProviderRequestsAllowed"] is False
            and report["keychainService"].endswith(".acceptance." + run_id)
            and paths and all(root in Path(p).resolve().parents for p in paths),
            "Archive did not confirm isolated startup.")


def update_tools(derived):
    return derived / "SourcePackages/artifacts/sparkle/Sparkle/bin"


def update_key(derived, initialize):
    # Use the signing tools resolved by Xcode from the project's locked package.
    tool = update_tools(derived) / "generate_keys"
    if initialize:
        run("Private update key initialization", tool, "--account", UPDATE_ACCOUNT)
    result = run("Private update key lookup", tool, "--account", UPDATE_ACCOUNT, "-p").strip()
    require(len(base64.b64decode(result, validate=True)) == 32, "Invalid private update public key.")
    return result.decode("ascii")


def publish(args, work, entitlements, destination, digest):
    # Only the final verified and stapled archive reaches this step. The
    # signature covers a fixed domain, the build and the SHA-256 of the ZIP.
    derived = work / "DerivedData"
    tool = update_tools(derived) / "sign_update"
    payload = work / "notice.bin"
    payload.write_bytes(f"Stockbar-Personal-v1\n{args.build}\n".encode("ascii") + digest)
    signature = run("Signing private update", tool, "--account", UPDATE_ACCOUNT, "-p", payload).strip()
    raw = base64.b64decode(signature, validate=True)
    require(len(raw) == 64, "Invalid private update signature.")
    notice = work / "release.update"
    notice.write_bytes(raw + payload.read_bytes())
    services = ROOT / "Stockbar/Services"
    publisher = work / "publish"
    run("Compiling iCloud delivery check", XCRUN, "swiftc", "-swift-version", "6",
        services / "PersonalUpdate.swift", services / "PersonalUpdateInstaller.swift",
        ROOT / "script/publish_personal.swift", "-o", publisher, timeout=240)
    run("Private iCloud delivery and readback", publisher, args.build, args.bundle_id,
        entitlements[APP_ID], args.team_id, args.update_key, notice, destination, timeout=300)


def package(args, work, profile, identity, entitlements, destination):
    print("Building unsigned Release in private temporary storage.", flush=True)
    derived = work / "DerivedData"
    run("Release build", "/usr/bin/xcodebuild", "build", "-project", ROOT / "Stockbar.xcodeproj",
        "-scheme", "Stockbar", "-configuration", "Release", "-destination", "platform=macOS",
        "-derivedDataPath", derived, "-disableAutomaticPackageResolution", "CODE_SIGN_STYLE=Manual",
        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGN_ENTITLEMENTS=", "PRODUCT_BUNDLE_IDENTIFIER=" + args.bundle_id,
        timeout=1800)
    app = work / "Stockbar.app"
    run("Release staging", DITTO, "--norsrc", derived / "Build/Products/Release/Stockbar.app", app)
    scan_bundle(app)
    if args.icloud_updates:
        args.update_key = update_key(derived, args.initialize_update_key)
    prepare(app, args, profile)
    entitlement_file = work / "personal.entitlements"
    entitlement_file.write_bytes(plistlib.dumps(entitlements))
    print("Signing private app and checking nested code.", flush=True)
    sign(app, identity, entitlement_file)
    verify(app, args, identity, profile, entitlements)
    submission = work / "submit.zip"
    archive(app, submission)
    print("Submitting to Apple for notarisation.", flush=True)
    result = json.loads(run("Notarisation", XCRUN, "notarytool", "submit", submission, "--wait",
                            "--keychain-profile", args.notary_profile, "--output-format", "json", timeout=3600))
    require(result.get("status") == "Accepted", "Apple did not accept the submission.")
    run("Stapling", XCRUN, "stapler", "staple", app)
    run("Ticket verification", XCRUN, "stapler", "validate", app)
    print("Verifying stapled archive and isolated launch.", flush=True)
    final = work / "stapled.zip"
    archive(app, final)
    extracted = work / "extracted"
    run("Archive extraction", DITTO, "-x", "-k", final, extracted)
    restored = extracted / "Stockbar.app"
    verify(restored, args, identity, profile, entitlements)
    run("Archive ticket verification", XCRUN, "stapler", "validate", restored)
    run("Gatekeeper assessment", "/usr/sbin/spctl", "--assess", "--type", "execute", restored)
    smoke(restored, work, args.bundle_id)
    # Link only a complete, verified file. Never replace an existing artifact.
    # Hash the verified bytes during the copy. The Swift publisher checks
    # the destination against this digest before delivery.
    hasher = hashlib.sha256() if args.icloud_updates else None
    with tempfile.NamedTemporaryFile(dir=destination.parent) as output:
        with final.open("rb") as source:
            for chunk in iter(lambda: source.read(256 * 1024), b""):
                output.write(chunk)
                if hasher is not None:
                    hasher.update(chunk)
        output.flush()
        os.link(output.name, destination)
    return hasher.digest() if hasher is not None else None


def main(argv):
    args = options(argv)
    os.umask(0o077)
    # Drop inherited build overrides, credentials, acceptance flags and provider settings.
    keep = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "DEVELOPER_DIR") if k in os.environ}
    os.environ.clear()
    os.environ.update(keep, PATH="/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL="C")
    source = private_path(args.profile)
    destination = None
    if args.output:
        output = private_path(args.output, directory=True)
        if args.build:
            destination = output / f"Stockbar-Personal-{args.build}.zip"
            require(not os.path.lexists(destination), "Output already exists.")
    temp = Path(os.fsdecode(run("Mac temporary directory", "/usr/bin/getconf", "DARWIN_USER_TEMP_DIR").strip()))
    require(temp.is_absolute() and ROOT not in temp.resolve(strict=True).parents and not temp.samefile(ROOT),
            "Unsafe temporary directory.")
    with tempfile.TemporaryDirectory(prefix="stockbar-personal-", dir=temp) as directory:
        work = Path(directory).resolve()
        os.environ["TMPDIR"] = str(work) + "/"
        for tool in ("xcodebuild", "notarytool", "stapler"):
            run("Xcode tool check", XCRUN, "--find", tool)
        profile = work / "personal.provisionprofile"
        profile.write_bytes(source.read_bytes())
        privacy(profile.read_bytes())
        decoded = read_profile(profile, work)
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        entitlements = check_profile(decoded, args, now)
        listing = run("Local identity lookup", SECURITY, "find-identity", "-v", "-p", "codesigning")
        identity = select_identity(decoded, args, listing)
        if args.preflight:
            print("Local preflight passed. Notary credentials were not tested.")
            return
        digest = package(args, work, profile, identity, entitlements, destination)
        print("Private archive verified:", destination.name, flush=True)
        if args.icloud_updates:
            print("Verifying the update and delivering to private iCloud Drive.", flush=True)
            publish(args, work, entitlements, destination, digest)
            print("The private update passed local iCloud Drive readback.")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Refusal as error:
        sys.exit(str(error))
    except (Exception, KeyboardInterrupt):
        sys.exit("Private packaging stopped. Check inputs, file permissions and local tools.")
