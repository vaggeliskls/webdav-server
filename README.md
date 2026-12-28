# 🌐 WebDAV Server

A lightweight, Docker-based WebDAV server built on Apache httpd with flexible per-folder access control and multiple authentication options.

> ⭐ **Find this useful?** Star the repo — it helps others discover the project.
>
> ☁️ **Looking for a managed cloud edition?** Check out [vaggeliskls/cloud-webdav-server](https://github.com/vaggeliskls/cloud-webdav-server).

> **Pre-built image:** `ghcr.io/vaggeliskls/webdav-server:latest`

> **Documentation:** https://vaggeliskls.github.io/webdav-server/

## 📋 Prerequisites

- Docker 20.0+

## ✨ Key Features

- 🗂️ **Per-folder access control** — different folders can have different auth rules and user restrictions
- 🌍 **Public folders** — mix unauthenticated and authenticated folders on the same server
- 👤 **Per-user permissions** — include or exclude specific users per folder
- 🔐 **Multiple auth methods** — Basic, Digest, LDAP, OAuth/OIDC (or LDAP + Basic combined)
- ⚙️ **Configurable methods** — control read-only vs read-write access per folder
- 🌐 **CORS support** — configurable for web clients
- ❤️ **Health check endpoint** — optional `/_health` route
- 🔁 **Proxy-ready** — works behind Traefik or any reverse proxy

## 🚀 Quick Start

```bash
docker compose up --build
```

Access at http://localhost. The compose file serves plain HTTP for local use — for a server reachable from a network, put it [behind a reverse proxy](docs/examples.md) for HTTPS and rate limiting.

For more deployment scenarios see [Deployment Examples](docs/examples.md).

## 📁 Folder Permissions

The main configuration point. Controls which folders exist, who can access them, and whether they are read-only or read-write.

```env
# Format: "/path:users:mode" comma-separated
# users: public        — no authentication required
#        *             — any authenticated user
#        alice bob     — specific users (space-separated)
#        * !charlie    — any authenticated user except charlie
# mode:  ro (uses RO_METHODS) | rw (uses RW_METHODS)
FOLDER_PERMISSIONS="/public:public:ro,/shared:*:ro,/private:alice bob:rw,/admin:admin:rw"
```

Prefix a username with `!` to exclude that user from an otherwise open folder:

```env
# All authenticated users can read /shared except charlie
FOLDER_PERMISSIONS="/shared:* !charlie:ro"

# Exclude multiple users
FOLDER_PERMISSIONS="/shared:* !charlie !dave:rw"
```

Folders are auto-created at startup (`AUTO_CREATE_FOLDERS=true`).

Leave `FOLDER_PERMISSIONS` empty to fall back to single-root mode (all paths, one auth method).

## 🔐 Authentication

Set auth method via environment variables. Authentication applies to all non-public folders.

### 🔑 Basic Auth

```env
BASIC_AUTH_ENABLED=true
BASIC_USERS="alice:alice123 bob:bob123"
```

### 🔐 Digest Auth

For enhanced security, enable Digest authentication (passwords never sent in plain text):

```env
BASIC_AUTH_ENABLED=false
DIGEST_AUTH_ENABLED=true
BASIC_USERS="alice:alice123 bob:bob123"
```

> **Note:** Basic and Digest are mutually exclusive. Apache's file-based providers use incompatible password formats and cannot run simultaneously. If both are set to `true`, Basic takes precedence.

### 🏢 LDAP

```env
LDAP_ENABLED=true
LDAP_URL=ldaps://ldap.example.com
LDAP_ATTRIBUTE=uid
LDAP_BASE_DN=ou=users,dc=example,dc=com
LDAP_BIND_DN=uid=searchuser,ou=users,dc=example,dc=com
LDAP_BIND_PASSWORD=securepassword
```

### ↩️ LDAP + Basic fallback

Set both flags to `true`. Apache tries LDAP first, falls back to the local user file if LDAP authentication fails.

```env
LDAP_ENABLED=true
BASIC_AUTH_ENABLED=true
```

### 🌐 OAuth / OpenID Connect

```env
OAUTH_ENABLED=true
OIDCProviderMetadataURL="http://keycloak/.well-known/openid-configuration"
OIDCRedirectURI="http://my-domain.local/redirect_uri"
OIDCCryptoPassphrase="<random, e.g. openssl rand -hex 32>"
OIDCClientID="webdav-client"
OIDCClientSecret="secret"
OIDCRemoteUserClaim="preferred_username"
OIDCScope="openid email profile"
```

> - `OIDCRedirectURI` is the login callback. It can be any unused path (it does not have to be inside a `FOLDER_PERMISSIONS` folder) and must be registered with the provider.
> - `OIDCRemoteUserClaim` is the claim matched against the users in `FOLDER_PERMISSIONS`. Not every provider sends `preferred_username`; use a claim yours does send (e.g. `email`, only if the provider verifies it).
> - Any other [mod_auth_openidc](https://github.com/OpenIDC/mod_auth_openidc) directive can be set as an environment variable of the same name (e.g. `OIDCSessionType=client-cookie`).
>
> Dex example: see **OAuth / OIDC with Dex** in [Examples](docs/examples.md). More provider examples: [mod_auth_openidc](https://github.com/OpenIDC/mod_auth_openidc)

## 🛠️ Method Control

```env
RO_METHODS="GET HEAD OPTIONS PROPFIND"
RW_METHODS="GET HEAD OPTIONS PROPFIND PUT DELETE MKCOL COPY MOVE LOCK UNLOCK PROPPATCH"
```

Override either variable to customise which HTTP methods are allowed per access mode.

See [WebDAV Methods Reference](docs/webdav-methods.md) for the full list of supported methods.

## 🧩 Optional Features

```env
# Configurable server hostname
SERVER_NAME=localhost

# CORS headers
CORS_ENABLED=false
CORS_ORIGIN=*

# Health check: GET /_health → 200 OK
HEALTH_CHECK_ENABLED=false

# Match folder rules regardless of letter case (/Secret == /secret).
# auto (default) detects case-insensitive storage — macOS / Windows bind
# mounts, SMB/CIFS volumes — at startup. true = always, false = never.
CASE_INSENSITIVE_PATHS=auto
```

## 🛡️ Security Defaults

```env
# Max size of a single upload in bytes. 0 = unlimited (default).
# Set a limit (e.g. 1073741824 = 1 GiB) if users with write access are not
# fully trusted — otherwise one upload can fill the disk.
LIMIT_REQUEST_BODY=0

# Content-Security-Policy sent with every response. The default blocks all
# script, so an uploaded .html / .svg cannot act with another user's login when
# opened in a browser. Set your own policy, or "off" to send none.
# CONTENT_SECURITY_POLICY="default-src 'none'; ..."
```

- **Use HTTPS.** The server speaks plain HTTP; put it [behind a reverse proxy](docs/examples.md) that adds TLS and rate limiting.
- **Symlinks are not followed**, so a link inside the data directory cannot expose files outside it.
- **Folder names are visible to anyone who can list the parent.** A `PROPFIND` on a folder returns the names of its direct sub-folders even when the caller may not open them (their contents stay protected). This is how Apache `mod_dav` works. If a folder's name is itself sensitive, do not give other users access to its parent.

## 🔒 Security Testing

```bash
./tests/run-all.sh
```

See [Security Tests](docs/tests.md) for all scenarios and options.

## 📚 References

- [Use Cases](docs/use-cases.md)
- [Deployment Examples](docs/examples.md)
- [Kubernetes / Helm](docs/kubernetes.md)
- [WebDAV Methods Reference](docs/webdav-methods.md)
- [Security Tests](docs/tests.md)
- [mod_auth_openidc](https://github.com/OpenIDC/mod_auth_openidc)
- [What is WebDAV?](https://www.jscape.com/blog/what-is-webdav)
