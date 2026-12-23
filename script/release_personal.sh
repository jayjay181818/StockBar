#!/bin/bash
# One command on the signing Mac. Never used by GitHub Actions.
set +x
set -euo pipefail
umask 077
unset CDPATH
if [[ $# -lt 1 || $# -gt 2 || ( $# == 2 && "$2" != "--initialize-update-key" ) ]]; then
  echo 'Usage: bash script/release_personal.sh BUILD [--initialize-update-key]' >&2
  exit 64
fi
here="$(cd -P -- "$(/usr/bin/dirname -- "$0")" && pwd)"
output="$HOME/Library/Application Support/Stockbar-Private"
profile="$output/Stockbar_Private.provisionprofile"
team="$(/usr/bin/security cms -D -i "$profile" 2>/dev/null |
  /usr/bin/python3 -I -B -c 'import plistlib,sys; print(plistlib.loads(sys.stdin.buffer.read())["TeamIdentifier"][0])' 2>/dev/null)" ||
  { echo 'Cannot read the local Developer ID profile.' >&2; exit 1; }
exec /bin/bash "$here/package_personal.sh" --acknowledge-private-signature \
  --team-id "$team" --profile "$profile" --notary-profile Stockbar-Private \
  --output "$output" --icloud-updates --build "$@"
