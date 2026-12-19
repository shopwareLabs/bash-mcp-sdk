#!/usr/bin/env bash
# Bare runs execute ShellCheck plus the debian and alpine suites; named legs run
# only those suites and skip ShellCheck. A bash-<major>.<minor> leg runs the
# Alpine image on that Bash. The CI `test` matrix also calls this with --no-build.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" > /dev/null && pwd)"
REPO_ROOT="$(dirname "${SCRIPT_DIR}")"
# A `bash-<major>.<minor>` CLI leg name: matches `bash-5.1` and `bash-5.3`,
# not `bash-5`, `bash-5.1.2` or `bash-foo`.
BASH_LEG_PATTERN='^bash-[0-9]+\.[0-9]+$'

STAGE_NAMES=()
STAGE_RESULTS=()

usage() {
    printf '%s\n' "usage: scripts/test-linux.sh [--no-build] [debian|alpine|bash-<major>.<minor> ...]" >&2
    printf '%s\n' "bare run: ShellCheck stage plus Debian and Alpine BATS suites" >&2
    printf '%s\n' "named legs: only those BATS suites; ShellCheck is skipped" >&2
    printf '%s\n' "bash-<major>.<minor>: the Alpine image on the official bash:<major>.<minor> base" >&2
    printf '%s\n' "environment: BASE_IMAGE_DEBIAN and BASE_IMAGE_ALPINE override base-image build args (bash-* legs ignore BASE_IMAGE_ALPINE)" >&2
    printf '%s\n' "             BATS_TEST_TIMEOUT sets the per-test timeout in seconds (default 90)" >&2
    printf '%s\n' "             JQ_VERSION installs that upstream static jq instead of the distro package" >&2
}

fail() {
    printf '%s\n' "error: $1" >&2
    exit 1
}

SHELLCHECK_VERSION_FILE="${REPO_ROOT}/.shellcheck-version"
if [[ ! -f "${SHELLCHECK_VERSION_FILE}" ]]; then
    fail "missing ${SHELLCHECK_VERSION_FILE}"
fi
SHELLCHECK_VERSION="$(cat "${SHELLCHECK_VERSION_FILE}")"
if [[ -z "${SHELLCHECK_VERSION}" ]]; then
    fail "empty ${SHELLCHECK_VERSION_FILE}"
fi
SHELLCHECK_IMAGE="koalaman/shellcheck-alpine:${SHELLCHECK_VERSION}"

record_stage() {
    STAGE_NAMES+=("$1")
    STAGE_RESULTS+=("$2")
}

dockerfile_for() {
    case "$1" in
        debian|alpine) printf '%s' "$1" ;;
        bash-*) printf '%s' alpine ;;
        *) return 1 ;;
    esac
}

base_image_for() {
    case "$1" in
        debian) printf '%s' "${BASE_IMAGE_DEBIAN:-}" ;;
        alpine) printf '%s' "${BASE_IMAGE_ALPINE:-}" ;;
        bash-*) printf 'bash:%s' "${1#bash-}" ;;
        *) return 1 ;;
    esac
}

# Build the test image for <distro> from its Dockerfile and optional base-image
# and jq version build args.
# Globals:
#   REPO_ROOT, JQ_VERSION, BASE_IMAGE_DEBIAN, BASE_IMAGE_ALPINE
# Arguments:
#   $1: distro leg (`debian`, `alpine`, or `bash-<major>.<minor>`)
# Returns:
#   The docker build status
build_image() {
    local distro="$1"
    local base_image
    local dockerfile
    local -a args=(build)

    dockerfile="$(dockerfile_for "${distro}")"
    args+=(-f "${REPO_ROOT}/docker/${dockerfile}.Dockerfile")
    args+=(-t "bash-mcp-sdk-test:${distro}")
    base_image="$(base_image_for "${distro}")"
    if [[ -n "${base_image}" ]]; then
        args+=(--build-arg "BASE_IMAGE=${base_image}")
    fi
    if [[ -n "${JQ_VERSION:-}" ]]; then
        args+=(--build-arg "JQ_VERSION=${JQ_VERSION}")
    fi
    args+=("${REPO_ROOT}/docker")

    docker "${args[@]}"
}

# Run ShellCheck through scripts/shellcheck.sh in the pinned shellcheck-alpine
# image.
# Globals:
#   REPO_ROOT, SHELLCHECK_IMAGE
# Arguments:
#   None
# Returns:
#   The docker run status
run_shellcheck_stage() {
    printf '%s\n' "==> ShellCheck (${SHELLCHECK_IMAGE})"
    docker run --rm \
        -v "${REPO_ROOT}:/repo:ro" \
        -w /repo \
        "${SHELLCHECK_IMAGE}" \
        sh /repo/scripts/shellcheck.sh
}

# A bash-* leg that resolves to another Bash would pass without testing the
# named Bash.
# Arguments:
#   $1: bash leg name (`bash-<major>.<minor>`)
# Outputs:
#   An error line on stderr on a mismatch
# Returns:
#   0 when the image's Bash matches the named version, 1 otherwise
verify_bash_version() {
    local distro="$1"
    local expected="${distro#bash-}"
    local found

    found="$(docker run --rm "bash-mcp-sdk-test:${distro}" bash -c 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"')" || return 1
    if [[ "${found}" != "${expected}" ]]; then
        printf '%s\n' "error: ${distro} expects Bash ${expected}, image runs Bash ${found}" >&2
        return 1
    fi
}

# Build (unless --no-build) and run the BATS suite in one distro container. A
# bash-<major>.<minor> leg first verifies the image runs the named Bash.
# Globals:
#   no_build, REPO_ROOT, BATS_TEST_TIMEOUT, BASH_LEG_PATTERN
# Arguments:
#   $1: distro leg (`debian`, `alpine`, or `bash-<major>.<minor>`)
# Returns:
#   The docker run status, or 1 when the build or Bash verification fails
run_distro_stage() {
    local distro="$1"

    if [[ "${no_build}" -eq 0 ]]; then
        printf '%s\n' "==> Build bash-mcp-sdk-test:${distro}"
        build_image "${distro}" || return 1
    fi

    if [[ "${distro}" =~ ${BASH_LEG_PATTERN} ]]; then
        verify_bash_version "${distro}" || return 1
    fi

    printf '%s\n' "==> Test bash-mcp-sdk-test:${distro}"
    docker run --rm --init \
        -e "BATS_TEST_TIMEOUT=${BATS_TEST_TIMEOUT:-90}" \
        -v "${REPO_ROOT}:/repo:ro" \
        -w /repo \
        "bash-mcp-sdk-test:${distro}" \
        /repo/.bats/bats-core/bin/bats --timing -r tests/
}

no_build=0
distros=()

for arg in "$@"; do
    case "${arg}" in
        --no-build) no_build=1 ;;
        debian|alpine) distros+=("${arg}") ;;
        bash-*)
            if [[ ! "${arg}" =~ ${BASH_LEG_PATTERN} ]]; then
                printf '%s\n' "error: unknown distro: ${arg}" >&2
                usage
                exit 2
            fi
            distros+=("${arg}")
            ;;
        -*)
            printf '%s\n' "error: unknown flag: ${arg}" >&2
            usage
            exit 2
            ;;
        *)
            printf '%s\n' "error: unknown distro: ${arg}" >&2
            usage
            exit 2
            ;;
    esac
done

command -v docker > /dev/null 2>&1 || fail "docker is not on PATH"

if [[ ! -x "${REPO_ROOT}/.bats/bats-core/bin/bats" ]]; then
    printf '%s\n' "==> Installing BATS into ${REPO_ROOT}/.bats"
    if ! "${REPO_ROOT}/.github/scripts/setup-bats.sh"; then
        fail "setup-bats.sh failed"
    fi
fi

if [[ "${#distros[@]}" -eq 0 ]]; then
    distros=(debian alpine)
    if ! run_shellcheck_stage; then
        record_stage shellcheck FAIL
    else
        record_stage shellcheck PASS
    fi
fi

for distro in "${distros[@]}"; do
    if ! run_distro_stage "${distro}"; then
        record_stage "${distro}" FAIL
    else
        record_stage "${distro}" PASS
    fi
done

failed=0
printf '\n%s\n' "==> Summary"
for i in "${!STAGE_NAMES[@]}"; do
    printf '%s  %s\n' "${STAGE_RESULTS[$i]}" "${STAGE_NAMES[$i]}"
    if [[ "${STAGE_RESULTS[$i]}" != "PASS" ]]; then
        failed=1
    fi
done
exit "${failed}"
