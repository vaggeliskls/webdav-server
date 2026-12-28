#!/bin/sh
set -e

CONF_DIR="/usr/local/apache2/conf"
DAV_DIR="/var/lib/dav"
FOLDERS_CONF="${CONF_DIR}/webdav-folders.conf"

RO_METHODS="${RO_METHODS:-GET HEAD OPTIONS PROPFIND}"
RW_METHODS="${RW_METHODS:-GET HEAD OPTIONS PROPFIND PUT DELETE MKCOL COPY MOVE LOCK UNLOCK PROPPATCH}"
export DAV_LOCK_DB="${DAV_LOCK_DB:-/tmp/DavLock}"
export DIRECTORY_SLASH="${DIRECTORY_SLASH:-On}"

# Request-hardening knobs (consumed by webdav.conf.template via envsubst).
# LIMIT_REQUEST_BODY=0 keeps uploads unlimited (default); set a byte count to
# stop one client filling the disk. DAV_DEPTH_INFINITY=Off blocks only
# recursive PROPFIND.
export LIMIT_REQUEST_BODY="${LIMIT_REQUEST_BODY:-0}"
export LIMIT_XML_REQUEST_BODY="${LIMIT_XML_REQUEST_BODY:-1048576}"
export DAV_DEPTH_INFINITY="${DAV_DEPTH_INFINITY:-Off}"

# Content-Security-Policy sent with every response. Uploaded files are served
# from the same origin as the server, so without it an uploaded .html / .svg
# could run script in another user's browser with that user's login. The
# default blocks all script; images, media, PDFs, the directory listing and
# same-origin stylesheets and fonts still load, so plain static pages keep
# their styling. Set CONTENT_SECURITY_POLICY=off to send no policy.
CONTENT_SECURITY_POLICY="${CONTENT_SECURITY_POLICY:-default-src 'none'; img-src 'self' data:; media-src 'self'; object-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self' data:; form-action 'none'; base-uri 'none'; frame-ancestors 'none'}"
if [ "$CONTENT_SECURITY_POLICY" = "off" ]; then
    export CSP_HEADER=""
else
    export CSP_HEADER="Header always set Content-Security-Policy \"${CONTENT_SECURITY_POLICY}\""
fi

# ---------------------------------------------------------------------------
# Write the auth directives block for a protected directory.
# Depends on the active auth method (LDAP / OAuth / Basic / Digest).
# ---------------------------------------------------------------------------
write_auth_directives() {
    local file="$1"

    if [ "$LDAP_ENABLED" = "true" ] && [ "$BASIC_AUTH_ENABLED" = "true" ]; then
        # Combined: try LDAP first, fall back to local Basic Auth file
        echo "--> Combined LDAP + Basic auth (provider chaining)"
        cat >> "$file" << EOF
    AuthType Basic
    AuthName "WebDAV"
    AuthBasicProvider ldap file
    AuthLDAPURL "${LDAP_URL}/${LDAP_BASE_DN}?${LDAP_ATTRIBUTE}"
    AuthLDAPBindDN "${LDAP_BIND_DN}"
    AuthLDAPBindPassword "${LDAP_BIND_PASSWORD}"
    AuthUserFile "${DAV_DIR}/user.passwd"
EOF

    elif [ "$LDAP_ENABLED" = "true" ]; then
        cat >> "$file" << EOF
    AuthType Basic
    AuthName "WebDAV"
    AuthBasicProvider ldap
    AuthLDAPURL "${LDAP_URL}/${LDAP_BASE_DN}?${LDAP_ATTRIBUTE}"
    AuthLDAPBindDN "${LDAP_BIND_DN}"
    AuthLDAPBindPassword "${LDAP_BIND_PASSWORD}"
EOF

    elif [ "$OAUTH_ENABLED" = "true" ]; then
        # Only AuthType goes inside the Directory block.
        # OIDC global directives are injected into the VirtualHost by apply_oauth_config.
        cat >> "$file" << 'EOF'
    AuthType openid-connect
EOF

    elif [ "$DIGEST_AUTH_ENABLED" = "true" ] && [ "$BASIC_AUTH_ENABLED" != "true" ]; then
        # Digest Auth only (Basic must be explicitly disabled)
        echo "--> Digest auth enabled"
        local realm="${DIGEST_REALM:-WebDAV}"
        cat >> "$file" << EOF
    AuthType Digest
    AuthName "${realm}"
    AuthDigestProvider file
    AuthUserFile "${DAV_DIR}/user.digest"
EOF

    else
        # Basic Auth (default)
        cat >> "$file" << EOF
    AuthType Basic
    AuthName "WebDAV"
    AuthUserFile "${DAV_DIR}/user.passwd"
EOF
    fi
}

# ---------------------------------------------------------------------------
# Write a Require line for a given users value and auth type.
#   users: "*"          → Require valid-user
#   users: "alice bob"  → Require user alice bob  (Basic)
#                       → Require ldap-user alice bob  (LDAP)
#                       → <RequireAny> Require claim ... (OAuth)
#   users: "* !charlie" → <RequireAll> valid-user + Require not user charlie
#
# Tokens prefixed with "!" are exclusions and generate "Require not" directives
# wrapped in a <RequireAll> block alongside the allow directive.
# ---------------------------------------------------------------------------
write_require() {
    local file="$1"
    local users="$2"
    local indent="$3"

    # Split tokens into allow_list and exclude_list (! prefix = exclude).
    # Disable glob expansion so a bare "*" in $users is not expanded to filenames.
    local allow_list=""
    local exclude_list=""
    set -f
    for u in $users; do
        case "$u" in
            !*) exclude_list="${exclude_list} ${u#!}" ;;
            *)  allow_list="${allow_list} ${u}" ;;
        esac
    done
    set +f
    allow_list="${allow_list# }"
    exclude_list="${exclude_list# }"

    if [ -n "$exclude_list" ]; then
        # Use <RequireAll> + <RequireNone> for exclusions.
        #
        # "Require not user X" returns NEUTRAL for non-X users, which causes
        # <RequireAll> to fail. <RequireNone> returns GRANTED when none of its
        # inner directives match — the correct semantics for exclusion.
        local claim="${OIDCRemoteUserClaim:-preferred_username}"
        echo "${indent}<RequireAll>" >> "$file"

        # Allow directive (empty allow_list or "*" both mean any valid user)
        if [ -z "$allow_list" ] || [ "$allow_list" = "*" ]; then
            echo "${indent}    Require valid-user" >> "$file"
        elif [ "$LDAP_ENABLED" = "true" ]; then
            echo "${indent}    Require ldap-user ${allow_list}" >> "$file"
        elif [ "$OAUTH_ENABLED" = "true" ]; then
            for u in $allow_list; do
                echo "${indent}    Require claim ${claim}:${u}" >> "$file"
            done
        else
            echo "${indent}    Require user ${allow_list}" >> "$file"
        fi

        # <RequireNone> returns GRANTED when none of its directives match,
        # and DENIED when any matches — exactly the "exclude these users" logic.
        echo "${indent}    <RequireNone>" >> "$file"
        for u in $exclude_list; do
            if [ "$LDAP_ENABLED" = "true" ]; then
                echo "${indent}        Require ldap-user ${u}" >> "$file"
            elif [ "$OAUTH_ENABLED" = "true" ]; then
                echo "${indent}        Require claim ${claim}:${u}" >> "$file"
            else
                echo "${indent}        Require user ${u}" >> "$file"
            fi
        done
        echo "${indent}    </RequireNone>" >> "$file"

        echo "${indent}</RequireAll>" >> "$file"
        return
    fi

    # No exclusions — original behaviour
    if [ "$users" = "*" ]; then
        echo "${indent}Require valid-user" >> "$file"
        return
    fi

    if [ "$LDAP_ENABLED" = "true" ]; then
        echo "${indent}Require ldap-user ${users}" >> "$file"
    elif [ "$OAUTH_ENABLED" = "true" ]; then
        local claim="${OIDCRemoteUserClaim:-preferred_username}"
        if [ "$(echo "$users" | wc -w)" -eq 1 ]; then
            echo "${indent}Require claim ${claim}:${users}" >> "$file"
        else
            echo "${indent}<RequireAny>" >> "$file"
            for u in $users; do
                echo "${indent}    Require claim ${claim}:${u}" >> "$file"
            done
            echo "${indent}</RequireAny>" >> "$file"
        fi
    else
        echo "${indent}Require user ${users}" >> "$file"
    fi
}

# ---------------------------------------------------------------------------
# Generate a single <Directory> block for one folder entry.
#   $1 = absolute directory path
#   $2 = users value  ("public" | "*" | "alice bob")
#   $3 = methods string (RO or RW)
# ---------------------------------------------------------------------------
write_directory_block() {
    local dir_path="$1"
    local users="$2"
    local methods="$3"

    local close_tag="</Directory>"
    if [ "$CASE_INSENSITIVE_FS" = "true" ]; then
        # The storage ignores case, so /Secret and /secret are the same folder.
        # A plain <Directory> compares case-sensitively and would let /SECRET
        # fall through to the parent's rules; match it case-insensitively.
        local dir_regex
        dir_regex=$(printf '%s' "${dir_path%/}" | sed 's/[][\\.*^$()+?{}|]/\\&/g')
        echo "<DirectoryMatch \"(?i)^${dir_regex}(/|\$)\">" >> "$FOLDERS_CONF"
        close_tag="</DirectoryMatch>"
    else
        echo "<Directory \"${dir_path}\">" >> "$FOLDERS_CONF"
    fi
    cat >> "$FOLDERS_CONF" << EOF
    Dav On
    Options Indexes
EOF

    if [ "$users" = "public" ]; then
        cat >> "$FOLDERS_CONF" << EOF
    <Limit ${methods}>
        Require all granted
    </Limit>
    <LimitExcept ${methods}>
        Require all denied
    </LimitExcept>
EOF
    else
        write_auth_directives "$FOLDERS_CONF"
        # Return 403 (not 401) when a valid user is denied by authorization,
        # so excluded users get a clear Forbidden rather than a re-auth challenge.
        echo "    AuthzSendForbiddenOnFailure On" >> "$FOLDERS_CONF"
        cat >> "$FOLDERS_CONF" << EOF
    <Limit ${methods}>
EOF
        write_require "$FOLDERS_CONF" "$users" "        "
        cat >> "$FOLDERS_CONF" << EOF
    </Limit>
    <LimitExcept ${methods}>
        Require all denied
    </LimitExcept>
EOF
    fi

    echo "$close_tag" >> "$FOLDERS_CONF"
    echo "" >> "$FOLDERS_CONF"
}

# ---------------------------------------------------------------------------
# Decide whether the data directory ignores case (macOS / Windows bind mounts,
# SMB/CIFS volumes). Sets CASE_INSENSITIVE_FS=true|false.
#   CASE_INSENSITIVE_PATHS=auto  (default) probe the data directory
#   CASE_INSENSITIVE_PATHS=true  always match folder rules case-insensitively
#   CASE_INSENSITIVE_PATHS=false never
# ---------------------------------------------------------------------------
detect_case_insensitive_fs() {
    local data_dir="${DAV_DIR}/data"
    case "${CASE_INSENSITIVE_PATHS:-auto}" in
        true)  CASE_INSENSITIVE_FS=true;  return ;;
        false) CASE_INSENSITIVE_FS=false; return ;;
    esac

    CASE_INSENSITIVE_FS=false
    local probe="${data_dir}/.webdav-case-probe-$$"
    if touch "$probe" 2>/dev/null; then
        [ -e "${data_dir}/.WEBDAV-CASE-PROBE-$$" ] && CASE_INSENSITIVE_FS=true
        rm -f "$probe"
    else
        # Read-only data: look for an existing entry reachable under another case.
        local entry name swapped
        for entry in "$data_dir"/*; do
            [ -e "$entry" ] || continue
            name=$(basename "$entry")
            swapped=$(printf '%s' "$name" | tr '[:lower:][:upper:]' '[:upper:][:lower:]')
            [ "$swapped" = "$name" ] && continue
            [ -e "${data_dir}/${swapped}" ] && CASE_INSENSITIVE_FS=true
            break
        done
    fi
    if [ "$CASE_INSENSITIVE_FS" = "true" ]; then
        echo "--> Data directory is case-insensitive — folder rules match any letter case"
    fi
}

# ---------------------------------------------------------------------------
# Warn about / refuse well-known placeholder secrets from the example config.
# ---------------------------------------------------------------------------
check_insecure_defaults() {
    if [ "$OAUTH_ENABLED" = "true" ] && \
       [ "$OIDCCryptoPassphrase" = "randomly_generated_secure_passphrase" ]; then
        echo "ERROR: OIDCCryptoPassphrase is still the example value. Set a random secret." >&2
        exit 1
    fi
    if [ "$OAUTH_ENABLED" = "true" ] && [ "${#OIDCCryptoPassphrase}" -lt 32 ]; then
        echo "WARNING: OIDCCryptoPassphrase is shorter than 32 characters. It encrypts the session" >&2
        echo "WARNING: cookies — use a random value, e.g. openssl rand -hex 32." >&2
    fi
    case " $BASIC_USERS " in
        *" alice:alice123 "*|*" bob:bob123 "*)
            echo "WARNING: BASIC_USERS contains the example credentials (alice:alice123 / bob:bob123)." >&2
            echo "WARNING: Anyone can log in with them — replace them before exposing this server." >&2
            if [ "$LDAP_ENABLED" = "true" ] && [ "$BASIC_AUTH_ENABLED" = "true" ]; then
                echo "WARNING: They are also accepted alongside LDAP. Set BASIC_AUTH_ENABLED=false for LDAP-only login." >&2
            fi
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Generate the per-folder config file.
# If FOLDER_PERMISSIONS is set, parse it.
# Otherwise fall back to a single root block (backward compat).
# ---------------------------------------------------------------------------
generate_folders_config() {
    > "$FOLDERS_CONF"

    if [ -z "$FOLDER_PERMISSIONS" ]; then
        # ---- Backward-compatible single root block -------------------------
        echo "--> FOLDER_PERMISSIONS not set — using single root directory with global auth"

        cat >> "$FOLDERS_CONF" << EOF
<Directory "${DAV_DIR}/data/">
    Dav On
    Options Indexes
EOF
        # Any enabled auth method protects the root. Public access is used only
        # when every auth method is off — never as a silent fallback.
        if [ "$LDAP_ENABLED" = "true" ] || [ "$OAUTH_ENABLED" = "true" ] || \
           [ "$BASIC_AUTH_ENABLED" = "true" ] || [ "$DIGEST_AUTH_ENABLED" = "true" ]; then
            echo "--> Authentication enabled — root requires a valid user"
            write_auth_directives "$FOLDERS_CONF"
            cat >> "$FOLDERS_CONF" << EOF
    <Limit ${RO_METHODS}>
        Require valid-user
    </Limit>
    <LimitExcept ${RO_METHODS}>
        Require all denied
    </LimitExcept>
EOF
        else
            echo "--> No authentication — public access"
            cat >> "$FOLDERS_CONF" << EOF
    <Limit ${RO_METHODS}>
        Require all granted
    </Limit>
    <LimitExcept ${RO_METHODS}>
        Require all denied
    </LimitExcept>
EOF
        fi

        echo "</Directory>" >> "$FOLDERS_CONF"
        return
    fi

    # ---- Parse FOLDER_PERMISSIONS -----------------------------------------
    # Format: "/path:users:mode,/path2:users2:mode2"
    # users: public | * | alice bob
    # mode:  ro | rw
    echo "--> Generating per-folder access config from FOLDER_PERMISSIONS"

    # Shortest path first: <DirectoryMatch> sections are merged in config order,
    # so a parent must be written before its sub-folders for them to override it.
    echo "$FOLDER_PERMISSIONS" | tr ',' '\n' | sed 's/^ *//' | \
        awk -F: '{ print length($1) "\t" $0 }' | sort -n -s | cut -f2- | \
        while IFS=':' read -r FOLDER_PATH FOLDER_USERS FOLDER_MODE; do
        [ -z "$FOLDER_PATH" ] && continue
        # Strip surrounding whitespace
        FOLDER_PATH=$(echo "$FOLDER_PATH" | tr -d ' ')
        FOLDER_MODE=$(echo "$FOLDER_MODE" | tr -d ' ')

        DIR_PATH="${DAV_DIR}/data${FOLDER_PATH}"

        # Auto-create folder if requested
        if [ "${AUTO_CREATE_FOLDERS:-true}" = "true" ]; then
            mkdir -p "$DIR_PATH"
        fi

        # Resolve methods
        if [ "$FOLDER_MODE" = "rw" ]; then
            METHODS="$RW_METHODS"
        else
            METHODS="$RO_METHODS"
        fi

        echo "--> Folder ${FOLDER_PATH}: users=[${FOLDER_USERS}] mode=${FOLDER_MODE}"
        write_directory_block "$DIR_PATH" "$FOLDER_USERS" "$METHODS"
    done
}

# ---------------------------------------------------------------------------
# Build the Basic Auth password file using htpasswd (bcrypt).
# ---------------------------------------------------------------------------
generate_passwd_file() {
    rm -f "${DAV_DIR}/user.passwd"
    touch "${DAV_DIR}/user.passwd"
    echo "$BASIC_USERS" | tr ' ' '\n' | while IFS=':' read -r USERNAME PASSWORD; do
        [ -z "$USERNAME" ] && continue
        htpasswd -B -b "${DAV_DIR}/user.passwd" "$USERNAME" "$PASSWORD"
        echo "--> Added user: ${USERNAME}"
    done
}

# ---------------------------------------------------------------------------
# Build the Digest Auth password file using htdigest (MD5).
# ---------------------------------------------------------------------------
generate_digest_file() {
    local realm="${DIGEST_REALM:-WebDAV}"
    rm -f "${DAV_DIR}/user.digest"
    touch "${DAV_DIR}/user.digest"
    echo "$BASIC_USERS" | tr ' ' '\n' | while IFS=':' read -r USERNAME PASSWORD; do
        [ -z "$USERNAME" ] && continue
        # htdigest expects: htdigest [-c] passwordfile realm username
        # We use echo to pipe the password to htdigest
        printf "%s\n%s\n" "$PASSWORD" "$PASSWORD" | htdigest "${DAV_DIR}/user.digest" "$realm" "$USERNAME" > /dev/null
        echo "--> Added user to digest file: ${USERNAME}"
    done
}

# ---------------------------------------------------------------------------
# Write the OIDC directives to conf/oidc.conf and include it in the VirtualHost.
# These cannot appear inside <Directory> blocks — VirtualHost level only.
#
# Every OIDC* environment variable becomes a directive of the same name. The
# values are written with printf (never through sed or eval-echo), so secrets
# containing & | * $ or repeated spaces reach Apache unchanged.
# ---------------------------------------------------------------------------
apply_oauth_config() {
    [ "$OAUTH_ENABLED" = "true" ] || return 0

    echo "--> OAuth/OIDC enabled — writing OIDC directives to conf/oidc.conf"
    local oidc_conf="${CONF_DIR}/oidc.conf"
    local var value
    : > "$oidc_conf"

    for var in $(env | sed -n 's/^\(OIDC[A-Za-z0-9_]*\)=.*/\1/p'); do
        eval "value=\${$var}"
        # Escape \ and " for an Apache double-quoted argument.
        value=$(printf '%s' "$value" | sed 's/[\\"]/\\&/g')
        printf '%s "%s"\n' "$var" "$value" >> "$oidc_conf"
    done

    # The callback (OIDCRedirectURI) must be handled by mod_auth_openidc even
    # when its path is outside every FOLDER_PERMISSIONS entry, where the root
    # "deny all" would otherwise answer 403 after login. The match is exact and
    # limited to GET/POST so it opens nothing else below that path.
    local callback_path callback_regex
    case "$OIDCRedirectURI" in
        *://*) callback_path="/$(printf '%s' "$OIDCRedirectURI" | sed 's|^[^:]*://[^/]*/\{0,1\}||')" ;;
        *)     callback_path="$OIDCRedirectURI" ;;
    esac
    callback_path="${callback_path%%[?#]*}"
    case "$callback_path" in
        /?*)
            callback_regex=$(printf '%s' "$callback_path" | sed 's/[][\\.*^$()+?{}|]/\\&/g')
            cat >> "$oidc_conf" << EOF
<LocationMatch "^${callback_regex}\$">
    AuthType openid-connect
    <Limit GET POST>
        Require valid-user
    </Limit>
    <LimitExcept GET POST>
        Require all denied
    </LimitExcept>
</LocationMatch>
EOF
            ;;
        *)
            echo "WARNING: OIDCRedirectURI has no path — it must point to an unused path such as /redirect_uri." >&2
            ;;
    esac

    sed -i 's|</VirtualHost>|    Include conf/oidc.conf\n</VirtualHost>|' \
        "${CONF_DIR}/virtualhost.conf"
}

# ---------------------------------------------------------------------------
# Apply CORS headers to virtualhost config if enabled.
# ---------------------------------------------------------------------------
apply_cors() {
    if [ "${CORS_ENABLED:-false}" = "true" ]; then
        echo "--> CORS enabled (origin: ${CORS_ORIGIN:-*})"
        sed -i "s|</VirtualHost>|    Header always set Access-Control-Allow-Origin \"${CORS_ORIGIN:-*}\"\n    Header always set Access-Control-Allow-Methods \"GET,PUT,DELETE,PROPFIND,OPTIONS,MKCOL,COPY,MOVE,LOCK,UNLOCK,HEAD\"\n    Header always set Access-Control-Allow-Headers \"Authorization,Content-Type,Depth,Destination,Overwrite,DAV,If\"\n    Header always set Access-Control-Allow-Credentials \"true\"\n</VirtualHost>|" \
            "${CONF_DIR}/virtualhost.conf"
    fi
}

# ---------------------------------------------------------------------------
# Add a health check endpoint if enabled.
# ---------------------------------------------------------------------------
apply_health_check() {
    if [ "${HEALTH_CHECK_ENABLED:-false}" = "true" ]; then
        echo "--> Health check enabled at /_health"
        echo "OK" > "${DAV_DIR}/health.html"
        sed -i "s|</VirtualHost>|    Alias /_health ${DAV_DIR}/health.html\n    <Location /_health>\n        Require all granted\n    </Location>\n</VirtualHost>|" \
            "${CONF_DIR}/virtualhost.conf"
    fi
}

# ---------------------------------------------------------------------------
# Block browser access if enabled (returns 403 for Mozilla/* User-Agents).
# ---------------------------------------------------------------------------
apply_browser_block() {
    if [ "${BROWSER_ACCESS_BLOCKED:-false}" = "true" ]; then
        echo "--> Browser access blocked (BROWSER_ACCESS_BLOCKED=true)"
        sed -i "s|</VirtualHost>|    SetEnvIf User-Agent \"Mozilla\" block_browser\n    <Location />\n        Order Allow,Deny\n        Allow from all\n        Deny from env=block_browser\n    </Location>\n</VirtualHost>|" \
            "${CONF_DIR}/virtualhost.conf"
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# Process config templates
envsubst < "${CONF_DIR}/webdav.conf.template"      > "${CONF_DIR}/webdav.conf"
envsubst < "${CONF_DIR}/virtualhost.conf.template" > "${CONF_DIR}/virtualhost.conf"

check_insecure_defaults

# Generate per-folder Apache config
detect_case_insensitive_fs
generate_folders_config

# Set up Basic Auth password file if needed
if [ "$BASIC_AUTH_ENABLED" = "true" ] && [ -z "$FOLDER_PERMISSIONS" ]; then
    generate_passwd_file
elif [ -n "$FOLDER_PERMISSIONS" ] && [ "$BASIC_AUTH_ENABLED" = "true" ]; then
    generate_passwd_file
elif [ -n "$FOLDER_PERMISSIONS" ] && [ "$LDAP_ENABLED" != "true" ] && [ "$OAUTH_ENABLED" != "true" ]; then
    # FOLDER_PERMISSIONS set but no explicit auth — generate passwd for any non-public folders
    generate_passwd_file
fi

# Set up Digest Auth password file if needed
if [ "$DIGEST_AUTH_ENABLED" = "true" ]; then
    generate_digest_file
fi

# Apply optional features to virtualhost
apply_oauth_config
apply_cors
apply_health_check
apply_browser_block

# Load mod_auth_openidc globally when OAuth is enabled.
# LoadModule must be at server level, not inside Directory blocks.
if [ "$OAUTH_ENABLED" = "true" ]; then
    # modules/mod_auth_openidc.so is linked at image build time (the modules
    # directory is not writable at runtime).
    if ! grep -q "auth_openidc_module" "${CONF_DIR}/httpd.conf"; then
        echo "LoadModule auth_openidc_module modules/mod_auth_openidc.so" >> "${CONF_DIR}/httpd.conf"
    fi
fi

# Include configs in main httpd.conf (append on each start — use a guard to prevent duplicates)
if ! grep -q "Include conf/webdav.conf" "${CONF_DIR}/httpd.conf"; then
    echo "Include conf/webdav.conf"      >> "${CONF_DIR}/httpd.conf"
    echo "Include conf/virtualhost.conf" >> "${CONF_DIR}/httpd.conf"
fi

exec "$@"
