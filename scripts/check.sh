#!/bin/bash
# Runs locally what the CI workflow runs, so a push only confirms what already
# passed here: the changelog check, shellcheck, ruff, the coverage of the Python
# code, the image build, the tests of the configuration and the publisher, the
# tests of the web page, the Page check (the page in a headless browser, as Home
# Assistant's ingress shows it) and the tests against a real Mosquitto broker.
# Keep the steps in step with .github/workflows/ci.yaml.
#
# Usage: scripts/check.sh [--no-broker]
#
# The Page check runs scripts/screenshots.py --check through uv with Playwright
# (Google Chrome, else Playwright's Chromium) and takes no screenshots.
#
# Needs Docker: the tests run inside the built image, as in CI, for the
# architecture of this machine (CI builds and tests amd64 and aarch64).
# The linters (shellcheck, ruff) come from PATH, else from a container image or uvx.
# Only the app configuration linter (frenck/action-addon-linter) and the
# AppArmor profile step (it needs a Linux kernel with AppArmor) run in CI alone.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

readonly IMAGE=time-server:check
readonly NET=time-server-check
readonly BROKER=time-server-check-broker
# ruff in the version of requirements_test.txt, which Dependabot keeps current
RUFF_VERSION=$(sed -n 's/^ruff==//p' requirements_test.txt)
readonly RUFF_VERSION
# As in CI: the coverage reached, rounded down; raised with it, never lowered
readonly COVERAGE_MIN=99
readonly PYTHON_IMAGE=python:3.14-slim@sha256:f184ac0582d6fbb935f7398493e0e2dc0a378afb0ee0ce9fe9cf42529e419f76
readonly PLAYWRIGHT_VERSION=1.66.1
readonly SHELLCHECK_IMAGE=koalaman/shellcheck:v0.12.0
readonly MOSQUITTO_IMAGE=eclipse-mosquitto:2.1.4-alpine@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4

no_broker=false
for arg in "$@"; do
    case "$arg" in
        --no-broker) no_broker=true ;;
        *) echo "unknown option $arg" >&2; exit 2 ;;
    esac
done

if ! docker info > /dev/null 2>&1; then
    echo "Docker is not running; the tests need it." >&2
    exit 2
fi

failed=()
skipped=("App configuration linter (CI only)" "AppArmor profile (CI only, needs a kernel with AppArmor)")

run() { # run <name> <command...>
    local name=$1
    shift
    echo "==> $name"
    if "$@"; then
        echo "    ok: $name"
    else
        echo "    FAILED: $name"
        failed+=("$name")
    fi
    echo
}

version=$(sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' time_server/config.yaml)

shell_scripts=(
    time_server/rootfs/etc/s6-overlay/s6-rc.d/*/run
    time_server/rootfs/usr/local/lib/mqtt-device.sh
    time_server/rootfs/usr/local/bin/chrony-mqtt-kpi
    time_server/rootfs/etc/s6-overlay/s6-rc.d/chrony/finish
    scripts/check.sh
    tests/test_app.sh tests/test_broker.sh tests/apparmor.sh tests/stubs/chronyc tests/stubs/mosquitto_*
)
shellcheck_run() {
    if command -v shellcheck > /dev/null; then
        shellcheck --shell=bash --severity=warning --external-sources "${shell_scripts[@]}"
    else
        docker run --rm -v "$PWD":/mnt:ro -w /mnt "$SHELLCHECK_IMAGE" \
            --shell=bash --severity=warning --external-sources "${shell_scripts[@]}"
    fi
}
ruff_run() {
    if command -v ruff > /dev/null && [[ "$(ruff --version)" == "ruff $RUFF_VERSION" ]]; then
        ruff check time_server/rootfs/usr/local/lib tests
    else
        uvx "ruff==$RUFF_VERSION" check time_server/rootfs/usr/local/lib tests
    fi
}
# Like CI on Linux (the page reads /proc), in a Python container with requirements_test.txt
coverage_run() {
    docker run --rm -v "$PWD":/src:ro -w /src -e COVERAGE_FILE=/tmp/.coverage -e PIP_ROOT_USER_ACTION=ignore \
        -e PIP_DISABLE_PIP_VERSION_CHECK=1 "$PYTHON_IMAGE" bash -c '
            pip install -q -r requirements_test.txt \
            && coverage run -m unittest discover -s tests -p "test_*.py" 2> /tmp/log \
            || { cat /tmp/log; exit 1; }
            coverage report --skip-covered --fail-under="$1"' _ "$COVERAGE_MIN"
}
in_image() { # in_image <docker run options...> -- <entrypoint> <arguments...>
    local -a options=()
    while [[ $1 != -- ]]; do
        options+=("$1")
        shift
    done
    shift
    docker run --rm "${options[@]}" -v "$PWD/tests:/tests:ro" --entrypoint "$1" "$IMAGE" "${@:2}"
}
broker_tests() {
    docker rm -f "$BROKER" > /dev/null 2>&1
    docker network rm "$NET" > /dev/null 2>&1
    docker network create "$NET" > /dev/null || return 1
    docker run -d --name "$BROKER" --network "$NET" --network-alias broker \
        -v "$PWD/tests/mosquitto.conf:/mosquitto/config/mosquitto.conf:ro" "$MOSQUITTO_IMAGE" > /dev/null || return 1
    in_image --network "$NET" --add-host supervisor:127.0.0.1 -- bash /tests/test_broker.sh
    local result=$?
    ((result)) && docker logs "$BROKER"
    docker rm -f "$BROKER" > /dev/null
    docker network rm "$NET" > /dev/null
    return "$result"
}

run "Changelog has the version $version" bash -c \
    '.github/scripts/changelog-section.sh time_server/CHANGELOG.md "$1" > /dev/null' _ "$version"
run "Links of the README and the documents" python3 .github/scripts/check-links.py
run "Shell scripts" shellcheck_run
run "Python" ruff_run
run "Coverage" coverage_run
run "Build" docker build -q --build-arg "BUILD_VERSION=$version" -t "$IMAGE" time_server
if [[ " ${failed[*]-} " == *" Build "* ]]; then
    echo "FAILED: ${failed[*]}"
    exit 1
fi
run "Test" in_image --network none -- bash /tests/test_app.sh
run "Test the web page" in_image --network none -- python3 -m unittest discover -s /tests -p 'test_*.py'
run "Page" uv run -q --with "playwright==$PLAYWRIGHT_VERSION" python scripts/screenshots.py --check --image "$IMAGE"
if $no_broker; then
    skipped+=("Against a real MQTT broker (--no-broker)")
else
    run "Against a real MQTT broker" broker_tests
fi

echo "===================="
# The ${arr[@]+"${arr[@]}"} form keeps an empty array from tripping `set -u` in the bash 3.2 of macOS
for name in ${skipped[@]+"${skipped[@]}"}; do
    echo "skipped: $name"
done
if ((${#failed[@]})); then
    echo "FAILED: ${failed[*]}"
    exit 1
fi
echo "All checks passed."
