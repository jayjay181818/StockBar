#!/usr/bin/env bash
# Writes Stockbar/Resources/requirements.lock: every package the Python helper
# installs, at an exact version with checksums, for Python 3.10 and later on
# any platform. requirements.txt stays the hand-edited list of direct pins.
#
#   bash script/update_python_lock.sh            keep current versions; only add
#                                                or drop what requirements.txt needs
#   bash script/update_python_lock.sh --upgrade  move every package to its newest
#                                                release that is at least a week old
#   bash script/update_python_lock.sh --upgrade-pins
#                                                move each exact pin in requirements.txt
#                                                to its newest release that is at least a
#                                                week old, and lock what that needs
#   bash script/update_python_lock.sh --check    fail if the lock does not match
#                                                requirements.txt (used by CI)
#
# Releases younger than a week are left for the next run, so a package that is
# pulled or found to be malicious soon after release never reaches the lock.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOURCES="$ROOT_DIR/Stockbar/Resources"
mode="${1:-}"
usage="Usage: $0 [--upgrade|--upgrade-pins|--check]"
case "$mode" in ""|--upgrade|--upgrade-pins|--check) ;; *) echo "$usage" >&2; exit 64 ;; esac
[[ $# -le 1 ]] || { echo "$usage" >&2; exit 64; }
command -v uv >/dev/null 2>&1 || { echo "uv is required: https://docs.astral.sh/uv/" >&2; exit 69; }

compile() {  # $1: output file, relative to Resources; further arguments go to uv
  local output="$1"; shift
  (cd "$RESOURCES" && uv pip compile requirements.txt \
    --quiet --universal --python-version 3.10 --generate-hashes --no-header \
    --output-file "$output" "$@")
}

a_week_ago() {
  python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc) - d.timedelta(days=7)).strftime("%Y-%m-%dT%H:%M:%SZ"))'
}

case "$mode" in
  --check)
    # Compiling over a copy keeps every locked version that still satisfies
    # requirements.txt, so newer releases since the lock was written do not
    # make this fail; only a real mismatch does.
    scratch="$(mktemp "$RESOURCES/.requirements.lock.check.XXXXXX")"
    trap 'rm -f "$scratch"' EXIT
    cp "$RESOURCES/requirements.lock" "$scratch"
    compile "$(basename "$scratch")"
    if ! diff -u "$RESOURCES/requirements.lock" "$scratch" >&2; then
      echo "requirements.lock does not match requirements.txt. Run: bash script/update_python_lock.sh" >&2
      exit 1
    fi
    echo "requirements.lock matches requirements.txt."
    ;;
  --upgrade)
    cutoff="$(a_week_ago)"
    compile requirements.lock --upgrade --exclude-newer "$cutoff"
    ;;
  --upgrade-pins)
    cutoff="$(a_week_ago)"
    # With every "==" read as ">=", uv finds the newest versions that work
    # together. The oldest supported Python decides, because one pin serves all.
    newest="$(sed -E 's/^([A-Za-z0-9._-]+)==/\1>=/' "$RESOURCES/requirements.txt" \
      | uv pip compile - --quiet --python-version 3.10 --no-header --no-annotate --exclude-newer "$cutoff")"
    python3 - "$RESOURCES/requirements.txt" "$newest" <<'PYTHON'
import re
import sys

path, newest = sys.argv[1:]
PIN = re.compile(r'^([A-Za-z0-9._-]+)==([^\s;]+)', re.M)


def key(name):
    return re.sub(r'[-_.]+', '-', name).lower()


versions = {key(name): version for name, version in PIN.findall(newest)}
with open(path) as file:
    text = file.read()
text = PIN.sub(lambda pin: f'{pin[1]}=={versions[key(pin[1])]}', text)
with open(path, 'w') as file:
    file.write(text)
PYTHON
    compile requirements.lock --exclude-newer "$cutoff"
    ;;
  "")
    compile requirements.lock
    ;;
esac
