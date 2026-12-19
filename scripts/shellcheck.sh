#!/bin/sh
# This script also runs inside koalaman/shellcheck-alpine, which has no Bash, so it must stay POSIX sh.
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd) || exit 1
cd "${SCRIPT_DIR}/.." || exit 1

find lib tests scripts .github/scripts -type f \
    \( -name '*.sh' -o -name '*.bats' -o -name '*.bash' \) \
    ! -path scripts/shellcheck.sh \
    -exec shellcheck --shell=bash --format=gcc {} +
# --shell=bash overrides this file's shebang, so lint it as POSIX sh here.
shellcheck --shell=sh --format=gcc scripts/shellcheck.sh
