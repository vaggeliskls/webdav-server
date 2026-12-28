#!/bin/sh
# Scenario 8: OAuth / OIDC login against a real provider (Dex)
#   A. Unauthenticated requests are redirected to the provider
#   B. Login works with the callback outside every FOLDER_PERMISSIONS entry
#   C. Folder rules follow the OIDC identity (per-user isolation, read-only)
#   D. The callback path opens nothing else; logout cannot redirect off-site
#   E. A client secret with shell/sed special characters reaches Apache intact
#
# Dex, the server and a curl "browser" share a private Docker network so that
# the issuer URL is the same for the server and for the client. No host port
# is published.
#
# Usage:
#   ./tests/scenario-8-oidc.sh            # build image then test
#   ./tests/scenario-8-oidc.sh --no-build  # skip docker build

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/lib.sh"

IMAGE="${WEBDAV_IMAGE:-webdav-test}"
DEX_IMAGE="${DEX_IMAGE:-ghcr.io/dexidp/dex:v2.41.1}"
CURL_IMAGE="${CURL_IMAGE:-curlimages/curl:8.11.1}"
NETWORK="webdav-scenario-8"
CONTAINER="webdav-scenario-8"
DEX="webdav-scenario-8-dex"
CLIENT="webdav-scenario-8-client"
BASE_URL="http://webdav:8080"
# Deliberately awkward: & | * and a double space used to corrupt the config.
CLIENT_SECRET='s3cr&t|with*odd  chars'
# bcrypt hash of "password"
PASSWORD_HASH='$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W'

printf "${BLUE}\n"
printf "  Scenario 8: OAuth / OIDC with Dex\n"
printf "  Target: %s (inside Docker network %s)\n" "$BASE_URL" "$NETWORK"
printf "${NC}\n"

NO_BUILD=0
for arg in "$@"; do
    case "$arg" in --no-build) NO_BUILD=1 ;; esac
done

if [ "$NO_BUILD" -eq 0 ]; then
    echo "Building image: $IMAGE"
    docker build -t "$IMAGE" "$REPO_ROOT"
fi

WORK_DIR="$(mktemp -d)"

cleanup() {
    printf "\n${YELLOW}Stopping containers${NC}\n"
    docker rm -f "$CONTAINER" "$DEX" "$CLIENT" >/dev/null 2>&1 || true
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
}
CONTAINER_NAME="$CONTAINER"
trap cleanup EXIT INT TERM
cleanup >/dev/null 2>&1
WORK_DIR="$(mktemp -d)"

cat > "$WORK_DIR/dex.yaml" << YAML
issuer: http://dex:5556/dex
storage:
  type: memory
web:
  http: 0.0.0.0:5556
oauth2:
  skipApprovalScreen: true
staticClients:
  - id: webdav-client
    name: WebDAV
    secret: '${CLIENT_SECRET}'
    redirectURIs:
      - ${BASE_URL}/redirect_uri
enablePasswordDB: true
staticPasswords:
  - email: alice@example.com
    hash: '${PASSWORD_HASH}'
    username: alice
    userID: 11111111-1111-1111-1111-111111111111
  - email: bob@example.com
    hash: '${PASSWORD_HASH}'
    username: bob
    userID: 22222222-2222-2222-2222-222222222222
YAML
chmod 644 "$WORK_DIR/dex.yaml"

docker network create "$NETWORK" >/dev/null

docker run -d --name "$DEX" --network "$NETWORK" --network-alias dex \
    -v "$WORK_DIR/dex.yaml:/etc/dex/config.yaml:ro" \
    "$DEX_IMAGE" dex serve /etc/dex/config.yaml >/dev/null

docker run -d --name "$CLIENT" --network "$NETWORK" \
    "$CURL_IMAGE" sleep 600 >/dev/null

# Run curl inside the client container
ccurl() {
    docker exec "$CLIENT" curl -s --connect-timeout 5 --max-time 15 "$@"
}
cstatus() {
    ccurl -o /dev/null -w "%{http_code}" "$@"
}
assert_code() {
    local description="$1" expected="$2" actual
    shift 2
    actual=$(cstatus "$@")
    if [ "$actual" = "$expected" ]; then
        pass "$description (HTTP $actual)"
    else
        fail "$description — expected HTTP $expected, got HTTP $actual"
        info "curl args: $*"
    fi
}

printf "  Waiting for Dex"
i=0
until ccurl -f -o /dev/null http://dex:5556/dex/.well-known/openid-configuration; do
    i=$((i + 1))
    if [ "$i" -gt 20 ]; then
        printf "\n${RED}ERROR: Dex did not become ready${NC}\n"
        docker logs "$DEX" 2>&1 || true
        exit 1
    fi
    printf "."
    sleep 1
done
printf " ready\n"

# The callback (/redirect_uri) is deliberately outside every folder.
docker run -d --name "$CONTAINER" --network "$NETWORK" --network-alias webdav \
    -e SERVER_NAME=webdav \
    -e BASIC_AUTH_ENABLED=false \
    -e OAUTH_ENABLED=true \
    -e HEALTH_CHECK_ENABLED=true \
    -e AUTO_CREATE_FOLDERS=true \
    -e FOLDER_PERMISSIONS="/public:public:ro,/shared:*:ro,/alice:alice@example.com:rw,/bob:bob@example.com:rw" \
    -e OIDCProviderMetadataURL="http://dex:5556/dex/.well-known/openid-configuration" \
    -e OIDCRedirectURI="${BASE_URL}/redirect_uri" \
    -e OIDCCryptoPassphrase="0123456789abcdef0123456789abcdef" \
    -e OIDCClientID="webdav-client" \
    -e OIDCClientSecret="$CLIENT_SECRET" \
    -e OIDCProviderTokenEndpointAuth="client_secret_post" \
    -e OIDCRemoteUserClaim="email" \
    -e OIDCScope="openid email profile" \
    "$IMAGE" >/dev/null

printf "  Waiting for server"
i=0
until ccurl -f -o /dev/null "${BASE_URL}/_health"; do
    i=$((i + 1))
    if [ "$i" -gt 20 ]; then
        printf "\n${RED}ERROR: server did not become ready${NC}\n"
        dump_logs
        exit 1
    fi
    printf "."
    sleep 1
done
printf " ready\n"

docker exec "$CONTAINER" sh -c 'cd /var/lib/dav/data &&
    echo pub > public/p.txt && echo sh > shared/s.txt &&
    echo a > alice/a.txt && echo b > bob/b.txt'

# Browser login: follow the redirect to Dex, post the form, follow back.
# Leaves the session in /tmp/<name>.jar inside the client container.
login() {
    local name="$1" email="$2" jar="/tmp/$1.jar" auth_url login_url
    docker exec "$CLIENT" rm -f "$jar"
    auth_url=$(ccurl -o /dev/null -c "$jar" -b "$jar" -w '%{redirect_url}' "${BASE_URL}/shared/")
    login_url=$(ccurl -L -o /dev/null -c "$jar" -b "$jar" -w '%{url_effective}' "$auth_url")
    ccurl -L -o /dev/null -c "$jar" -b "$jar" -w '%{http_code} %{url_effective}' \
        --data-urlencode "login=${email}" --data-urlencode "password=password" "$login_url"
}

# ---------------------------------------------------------------------------
print_header "Unauthenticated access"
assert_code "Public folder needs no login" 200 "${BASE_URL}/public/p.txt"
assert_code "Protected folder redirects to the provider" 302 "${BASE_URL}/alice/a.txt"
LOCATION=$(ccurl -o /dev/null -w '%{redirect_url}' "${BASE_URL}/alice/a.txt")
case "$LOCATION" in
    http://dex:5556/dex/auth*code_challenge_method=S256*) pass "Redirect targets Dex and uses PKCE (S256)" ;;
    *) fail "Unexpected login redirect: $LOCATION" ;;
esac
assert_code "Root stays denied" 403 "${BASE_URL}/"

# ---------------------------------------------------------------------------
print_header "Login (callback outside every folder, awkward client secret)"
RESULT=$(login alice alice@example.com)
if [ "$RESULT" = "200 ${BASE_URL}/shared/" ]; then
    pass "alice logs in and lands on the requested folder"
else
    fail "alice login failed — got: $RESULT"
    dump_logs
fi
RESULT=$(login bob bob@example.com)
if [ "$RESULT" = "200 ${BASE_URL}/shared/" ]; then
    pass "bob logs in and lands on the requested folder"
else
    fail "bob login failed — got: $RESULT"
fi
if docker exec "$CONTAINER" grep -qF "OIDCClientSecret \"${CLIENT_SECRET}\"" /usr/local/apache2/conf/oidc.conf; then
    pass "Client secret is written to the config unchanged"
else
    fail "Client secret was altered in conf/oidc.conf"
fi

# ---------------------------------------------------------------------------
print_header "Folder rules follow the OIDC identity"
A="-b /tmp/alice.jar"
B="-b /tmp/bob.jar"
assert_code "alice reads the shared folder" 200 $A "${BASE_URL}/shared/s.txt"
assert_code "alice reads her folder" 200 $A "${BASE_URL}/alice/a.txt"
assert_code "alice writes to her folder" 201 $A -X PUT -d x "${BASE_URL}/alice/new.txt"
assert_code "alice lists her folder" 207 $A -X PROPFIND -H "Depth: 1" "${BASE_URL}/alice/"
assert_code "alice cannot read bob's folder" 403 $A "${BASE_URL}/bob/b.txt"
assert_code "alice cannot list bob's folder" 403 $A -X PROPFIND -H "Depth: 1" "${BASE_URL}/bob/"
assert_code "alice cannot write to bob's folder" 403 $A -X PUT -d x "${BASE_URL}/bob/evil.txt"
assert_code "alice cannot delete from bob's folder" 403 $A -X DELETE "${BASE_URL}/bob/b.txt"
assert_code "alice cannot COPY out of bob's folder" 403 $A -X COPY \
    -H "Destination: ${BASE_URL}/alice/stolen.txt" "${BASE_URL}/bob/b.txt"
assert_code "alice cannot MOVE into bob's folder" 403 $A -X MOVE \
    -H "Destination: ${BASE_URL}/bob/planted.txt" "${BASE_URL}/alice/new.txt"
assert_code "alice cannot write to the read-only folder" 403 $A -X PUT -d x "${BASE_URL}/shared/x.txt"
assert_code "bob reads his folder" 200 $B "${BASE_URL}/bob/b.txt"
assert_code "bob cannot read alice's folder" 403 $B "${BASE_URL}/alice/a.txt"

# ---------------------------------------------------------------------------
print_header "Callback path and logout"
assert_code "PUT on the callback path is denied" 403 $A -X PUT -d x "${BASE_URL}/redirect_uri"
assert_code "MKCOL on the callback path is denied" 403 $A -X MKCOL "${BASE_URL}/redirect_uri/"
assert_code "Paths below the callback are denied" 403 $A -X PUT -d x "${BASE_URL}/redirect_uri/x.txt"
if docker exec "$CONTAINER" test -e /var/lib/dav/data/redirect_uri; then
    fail "Something was created at the callback path in the data directory"
else
    pass "Nothing was created at the callback path"
fi
assert_code "Logout refuses an off-site redirect" 400 -G \
    --data-urlencode "logout=http://evil.example/" "${BASE_URL}/redirect_uri"
assert_code "Logout to the same host is accepted" 302 $B -G \
    --data-urlencode "logout=${BASE_URL}/public/p.txt" "${BASE_URL}/redirect_uri"
assert_code "bob's session is gone after logout" 302 $B "${BASE_URL}/bob/b.txt"

print_summary
[ "$FAIL" -eq 0 ]
