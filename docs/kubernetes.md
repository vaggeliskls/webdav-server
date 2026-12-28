# ☸️ Kubernetes / Helm Examples

Deploy the WebDAV server on Kubernetes using the Helm chart.

## Install the chart

All published chart versions are available at [ghcr.io/vaggeliskls/charts/webdav-server](https://github.com/vaggeliskls/webdav-server/pkgs/container/charts%2Fwebdav-server).

The chart is published with every [release](https://github.com/vaggeliskls/webdav-server/releases), and its version matches the release tag: chart `2.4.0` deploys the image `ghcr.io/vaggeliskls/webdav-server:2.4.0`. Set `image.tag` to deploy a different image.

```bash
# From OCI registry (GitHub Packages)
helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  --version 2.4.0 \
  -n webdav --create-namespace

# From local source
helm install webdav ./kubernetes \
  -n webdav --create-namespace
```

> **The chart ships no default users.** With the default `basicAuth.enabled: true`
> you must set `basicAuth.users`, otherwise the install stops with
> `basicAuth.users is empty`. The alternatives are enabling `ldap` / `oauth`, or
> `basicAuth.enabled=false` for a public-only server. Every example below sets
> one of these.

### Passwords and other secrets

`basicAuth.users`, `ldap.bindPassword`, `oauth.clientSecret` and `oauth.cryptoPassphrase` are stored in a Kubernetes Secret, but they reach it through your Helm values. Keep them out of values files you commit — pass them at install time instead:

```bash
helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  -n webdav --create-namespace \
  -f my-values.yaml \
  --set basicAuth.users="alice:$ALICE_PASSWORD bob:$BOB_PASSWORD"
```

Passwords cannot contain spaces (users are space-separated). Replace every `<password>` placeholder in the examples below with your own value.

To keep secrets out of Helm entirely, create the Secret yourself and point the chart at it. The chart then creates no Secret of its own:

```bash
kubectl create secret generic webdav-credentials -n webdav \
  --from-literal=BASIC_USERS="alice:$ALICE_PASSWORD bob:$BOB_PASSWORD"

helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  -n webdav --create-namespace \
  --set existingSecret=webdav-credentials
```

The Secret may contain `BASIC_USERS`, `LDAP_BIND_PASSWORD`, `OIDCClientSecret` and `OIDCCryptoPassphrase` — only the keys your auth method needs.

---

## 1. 🌍 Public read-only server (no auth)

```bash
helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  -n webdav --create-namespace \
  --set folderPermissions="/files:public:ro" \
  --set autoCreateFolders=true \
  --set basicAuth.enabled=false \
  --set ingress.enabled=true \
  --set ingress.host=webdav.example.com
```

Or with a values file:

```yaml
# values-public.yaml
folderPermissions: "/files:public:ro"
autoCreateFolders: true
basicAuth:
  enabled: false
ingress:
  enabled: true
  host: webdav.example.com
```

```bash
helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  -n webdav --create-namespace \
  -f values-public.yaml
```

---

## 2. 🔑 Basic Auth — single private folder

```yaml
# values-basic-auth.yaml
folderPermissions: "/files:*:rw"
autoCreateFolders: true
basicAuth:
  enabled: true
  users: "alice:<password> bob:<password>"
ingress:
  enabled: true
  host: webdav.example.com
```

```bash
helm install webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  -n webdav --create-namespace \
  -f values-basic-auth.yaml
```

---

## 3. 📁 Per-user isolated folders

Each user can only access their own folder. A shared read-only folder is available to all.

```yaml
# values-user-isolation.yaml
folderPermissions: "/alice:alice:rw,/bob:bob:rw,/shared:*:ro"
autoCreateFolders: true
basicAuth:
  enabled: true
  users: "alice:<password> bob:<password>"
ingress:
  enabled: true
  host: webdav.example.com
```

---

## 4. 🔒 Public + private folders (mixed access)

```yaml
# values-mixed.yaml
folderPermissions: "/public:public:ro,/private:alice:rw"
autoCreateFolders: true
basicAuth:
  enabled: true
  users: "alice:<password>"
ingress:
  enabled: true
  host: webdav.example.com
```

---

## 5. 🌐 Behind an ingress controller

### Traefik

```yaml
# values-traefik.yaml
serverName: webdav.example.com
ingress:
  enabled: true
  host: webdav.example.com
  annotations:
    traefik.ingress.kubernetes.io/router.entrypoints: web,websecure
```

### nginx

```yaml
# values-nginx.yaml
serverName: webdav.example.com
ingress:
  enabled: true
  host: webdav.example.com
  annotations:
    nginx.ingress.kubernetes.io/proxy-body-size: "0"
    nginx.ingress.kubernetes.io/proxy-read-timeout: "600"
    nginx.ingress.kubernetes.io/proxy-send-timeout: "600"
```

### Rate limiting and upload size

The server does not limit how often a client may call it. Add a per-client rate limit in your ingress controller to slow down password guessing and request floods — every controller has its own setting for this (for example, ingress-nginx uses the `nginx.ingress.kubernetes.io/limit-rps` annotation).

Upload size is capped in the server, not the ingress: `requestHardening.limitRequestBody` (bytes, `"0"` = unlimited, the default). If you set a limit, make sure the ingress does not apply a smaller one of its own.

---

## 6. 🔐 TLS (HTTPS)

```yaml
# values-tls.yaml
serverName: webdav.example.com
ingress:
  enabled: true
  host: webdav.example.com
  tls:
    enabled: true
    secretName: webdav-tls
```

Use TLS for any server with authentication — Basic auth sends the password with every request, so over plain HTTP it can be read in transit.

Provide the TLS secret separately:

```bash
kubectl create secret tls webdav-tls \
  --cert=tls.crt \
  --key=tls.key \
  -n webdav
```

---

## 7. 💾 Custom storage size and class

```yaml
# values-storage.yaml
persistence:
  enabled: true
  storageClass: "fast-ssd"
  size: 50Gi
```

---

## 8. 🔬 LDAP Authentication

```yaml
# values-ldap.yaml
folderPermissions: "/files:*:rw"
basicAuth:
  enabled: false
ldap:
  enabled: true
  url: "ldaps://ldap.example.com"
  attribute: "uid"
  baseDN: "ou=users,dc=example,dc=com"
  bindDN: "uid=searchuser,ou=users,dc=example,dc=com"
  bindPassword: "<bind-password>"
ingress:
  enabled: true
  host: webdav.example.com
```

> Keep `basicAuth.enabled: false` for LDAP-only login. If both are enabled, the
> local `basicAuth.users` are accepted **alongside** LDAP users — useful for a
> break-glass admin account, but every local user can then log in to any folder
> open to `*`.

---

## 9. 🧱 Network policy

Restrict which pods may reach the server, and optionally what the server may reach. Requires a CNI that enforces NetworkPolicy (Calico, Cilium, …).

```yaml
# values-networkpolicy.yaml
networkPolicy:
  enabled: true
  # Only the ingress controller's namespace may connect (empty = anyone)
  ingressFrom:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ingress-nginx
  # Outbound: DNS only. Add your LDAP server / OIDC provider to extraEgress.
  restrictEgress: true
  extraEgress: []
```

---

## 10. 🛡️ Content-Security-Policy

Every response carries a Content-Security-Policy that blocks all script, so an uploaded `.html` or `.svg` cannot act with another user's login when opened in a browser. Images, media, PDFs and the directory listing still render.

```yaml
requestHardening:
  # "" = built-in default, "off" = send no policy, or your own policy string
  contentSecurityPolicy: ""
```

---

## Upgrading

```bash
helm upgrade webdav oci://ghcr.io/vaggeliskls/charts/webdav-server \
  --version 2.4.0 \
  -n webdav \
  -f my-values.yaml
```

## Uninstalling

```bash
helm uninstall webdav -n webdav
# PVC is retained by default — delete manually if no longer needed
kubectl delete pvc webdav-data -n webdav
```
