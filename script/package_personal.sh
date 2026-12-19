#!/bin/bash
# Private Mac only. Keep the public ad hoc release workflow separate.
set +x
set -euo pipefail
umask 077
unset CDPATH
here="$(cd -P -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec /usr/bin/python3 -I -B "$here/package_personal.py" "$@"
