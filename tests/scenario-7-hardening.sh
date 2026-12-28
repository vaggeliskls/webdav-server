#!/bin/sh
# Scenario 7: Hardening regressions
#   A. Digest auth in legacy single-root mode must not fall back to public access
#   B. Folder rules must hold under a different letter case (case-insensitive storage)
#   C. Symlinks inside the data directory must not be followed
#   D. Content-Security-Policy is sent; server binaries are not writable
#
# Usage:
#   ./tests/scenario-7-hardening.sh            # build image then test
#   ./tests/scenario-7-hardening.sh --no-build  # skip docker build

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/lib.sh"

PORT="${WEBDAV_PORT:-8080}"
BASE_URL="http://localhost:${PORT}"
IMAGE="${WEBDAV_IMAGE:-webdav-test}"
CONTAINER="webdav-scenario-7"

printf "${BLUE}\n"
printf "  Scenario 7: Hardening regressions\n"
printf "  Target: %s\n" "$BASE_URL"
printf "${NC}\n"

NO_BUILD=0
for arg in "$@"; do
    case "$arg" in --no-build) NO_BUILD=1 ;; esac
done

if [ "$NO_BUILD" -eq 0 ]; then
    echo "Building image: $IMAGE"
    docker build -t "$IMAGE" "$REPO_ROOT"
fi

setup_cleanup "$CONTAINER"

# ---------------------------------------------------------------------------
# A. Legacy mode (no FOLDER_PERMISSIONS) + Digest only
# ---------------------------------------------------------------------------
docker run -d --name "$CONTAINER" \
    -p "${PORT}:8080" \
    -e SERVER_NAME=localhost \
    -e BASIC_AUTH_ENABLED=false \
    -e DIGEST_AUTH_ENABLED=true \
    -e BASIC_USERS="alice:alice123" \
    -e HEALTH_CHECK_ENABLED=true \
    "$IMAGE"

wait_for_server "${BASE_URL}/_health"

print_header "Digest auth protects the legacy single root"
assert_status_in \
    "Unauthenticated GET / is rejected" \
    "401" \
    "${BASE_URL}/"
assert_status_in \
    "Digest-authenticated GET / is allowed" \
    "200" \
    --digest -u alice:alice123 \
    "${BASE_URL}/"

docker rm -f "$CONTAINER" >/dev/null 2>&1

# ---------------------------------------------------------------------------
# B + C. Public parent, restricted sub-folder, case-insensitive matching forced
#        (CASE_INSENSITIVE_PATHS=true behaves the same on any host filesystem).
#        /secret is listed before / to prove rule order does not matter.
# ---------------------------------------------------------------------------
docker run -d --name "$CONTAINER" \
    -p "${PORT}:8080" \
    -e SERVER_NAME=localhost \
    -e BASIC_AUTH_ENABLED=true \
    -e BASIC_USERS="alice:alice123 bob:bob123" \
    -e FOLDER_PERMISSIONS="/secret:alice:rw,/:public:ro,/v1.0:bob:rw" \
    -e CASE_INSENSITIVE_PATHS=true \
    -e HEALTH_CHECK_ENABLED=true \
    "$IMAGE"

wait_for_server "${BASE_URL}/_health"

docker exec "$CONTAINER" sh -c '
    echo topsecret > /var/lib/dav/data/secret/s.txt
    echo hello     > /var/lib/dav/data/hello.txt
    mkdir -p /var/lib/dav/data/SECRET /var/lib/dav/data/v1x0
    echo topsecret > /var/lib/dav/data/SECRET/s.txt 2>/dev/null || true
    echo open      > /var/lib/dav/data/v1x0/o.txt
    ln -s ../user.passwd /var/lib/dav/data/pw.txt'

print_header "Folder rules hold under a different letter case"
assert_status_in "Public root file is readable"               "200" "${BASE_URL}/hello.txt"
assert_status_in "Anonymous GET /secret/s.txt is rejected"    "401" "${BASE_URL}/secret/s.txt"
assert_status_in "Anonymous GET /SECRET/s.txt is rejected"    "401" "${BASE_URL}/SECRET/s.txt"
assert_status_in "Anonymous GET /Secret/ listing is rejected" "401" "${BASE_URL}/Secret/"
assert_status_in "bob GET /SECRET/s.txt is forbidden"         "403" -u bob:bob123 "${BASE_URL}/SECRET/s.txt"
assert_status_in "alice GET /SECRET/s.txt is allowed"         "200" -u alice:alice123 "${BASE_URL}/SECRET/s.txt"
assert_status_in "alice PUT /secret/new.txt is allowed"       "201 204" -u alice:alice123 -X PUT -d x "${BASE_URL}/secret/new.txt"
assert_status_in "alice PUT outside /secret is blocked"       "403 405" -u alice:alice123 -X PUT -d x "${BASE_URL}/new.txt"

print_header "Folder names are matched literally, not as patterns"
assert_status_in "Anonymous GET /v1.0/ is rejected"           "401" "${BASE_URL}/v1.0/"
assert_status_in "/v1x0 keeps the public root rules"          "200" "${BASE_URL}/v1x0/o.txt"

print_header "Uploaded HTML cannot run script (Content-Security-Policy)"
CSP=$(curl -s -o /dev/null -D - --max-time 10 "${BASE_URL}/hello.txt" | grep -i '^content-security-policy:' || true)
case "$CSP" in
    *"default-src 'none'"*) pass "Content-Security-Policy blocks script by default" ;;
    *) fail "Content-Security-Policy missing or too weak: [$CSP]" ;;
esac

print_header "Server binaries and modules are not writable by the server user"
if docker exec "$CONTAINER" sh -c '[ ! -w /usr/local/apache2/bin ] && [ ! -w /usr/local/apache2/modules ]'; then
    pass "bin/ and modules/ are read-only for the runtime user"
else
    fail "bin/ or modules/ is writable by the runtime user"
fi

print_header "Symlinks out of the data directory are not followed"
assert_status_in "GET of a symlink to the password file is refused" "403 404" "${BASE_URL}/pw.txt"

# ---------------------------------------------------------------------------
print_summary

if [ "$FAIL" -gt 0 ]; then
    dump_logs
    exit 1
fi
