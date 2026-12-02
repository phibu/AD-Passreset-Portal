# PassReset — Deployment Guide

PassReset (v2.0+) supports three Windows hosting modes plus cross-platform LDAP hosting. This
guide is the entry point: pick a mode below, then follow its section or the linked detailed guide.

The installer (`deploy/Install-PassReset.ps1`) selects the mode via `-HostingMode IIS|Service|Console`.
**IIS is the default**, and upgrades to an existing IIS install stay on IIS with no flag required.

---

## Choosing a hosting mode

| Mode | Best for | TLS termination | Detailed guide |
|------|----------|-----------------|----------------|
| **IIS** (default) | Domain-joined Windows servers, existing IIS estates | IIS HTTPS binding | [IIS-Setup.md](IIS-Setup.md) |
| **Windows Service** | Windows hosts without IIS; self-contained service | Kestrel (`Kestrel:HttpsCert`) | [§ Service mode](#service-mode) below |
| **Console** | Debugging, non-IIS hosts, container-style foreground runs | Kestrel | [§ Console mode](#console-mode) below |
| **Linux / Docker** | Any `net10.0` host (LDAP provider) | reverse proxy / Kestrel | [§ Docker](#docker) below + [AD-ServiceAccount-LDAP-Setup.md](AD-ServiceAccount-LDAP-Setup.md) |

Mode is captured once at startup. `HostingModeDetector` auto-detects IIS (via the
`ASPNETCORE_IIS_HTTPAUTH` environment variable) and Windows Service (via
`WindowsServiceHelpers.IsWindowsService()`); the installer's `-HostingMode` makes the choice
explicit at install time.

---

## IIS mode (default)

The canonical, fully detailed walkthrough — IIS roles, the .NET 10 Hosting Bundle, certificate
options, app-pool identity, binding, secrets, upgrade/reconfigure — lives in
**[IIS-Setup.md](IIS-Setup.md#step-1--enable-iis)**.

Quick start:

```powershell
pwsh -File .\deploy\Install-PassReset.ps1 -CertThumbprint "PASTE_THUMBPRINT_HERE"
# (-HostingMode IIS is the default and may be omitted)
```

---

## Service mode

Runs PassReset as a self-contained **Windows Service** with Kestrel terminating TLS directly —
no IIS required. Use this on Windows hosts where you don't want the IIS role.

### Install

```powershell
pwsh -File .\deploy\Install-PassReset.ps1 `
    -HostingMode    Service `
    -PhysicalPath   "C:\Program Files\PassReset" `
    -PublishFolder  ".\publish" `
    -CertThumbprint "PASTE_THUMBPRINT_HERE"
# Cert alternative (mutually exclusive with -CertThumbprint):
#   -PfxPath "C:\certs\passreset.pfx" -PfxPassword (Read-Host 'PFX password' -AsSecureString)
```

### Service identity

| Setting | Default | Notes |
|---------|---------|-------|
| `-ServiceAccount` | `NT SERVICE\PassReset` | A **virtual account** — created by the Service Control Manager with no password. Recommended. |
| `-ServicePassword` | *(none)* | Required **only** for a domain service account (e.g. `YOURDOMAIN\svc-passreset`); pass as a `SecureString`. |

The service is registered with startup type **AutomaticDelayedStart**. A domain account install
needs the same AD delegation as IIS mode — see
[AD-ServiceAccount-Setup.md](AD-ServiceAccount-Setup.md).

### TLS (Kestrel)

In Service mode the HTTPS certificate is read from the `Kestrel:HttpsCert` configuration section,
which the installer writes from `-CertThumbprint` / `-PfxPath`. Two forms are supported:

- **Store thumbprint** — `Thumbprint` + `StoreLocation` (default `LocalMachine`) + `StoreName`
  (default `My`). The validator forbids the `CurrentUser` store in Service mode (the service
  identity has no user profile).
- **PFX file** — `PfxPath` (+ optional `PfxPassword`).

Exactly one of the two must be set in Service mode; the `KestrelHttpsCertOptions` validator fails
fast at startup otherwise. Kestrel binds `0.0.0.0:443`.

### Self-signed certificate fallback

`-AllowSelfSignedCertificate` defaults to **`$true`**: if no certificate is supplied, the installer
generates a self-signed cert for the service. For production, supply a real cert via
`-CertThumbprint` or `-PfxPath`. Pass `-AllowSelfSignedCertificate:$false` to require an explicit cert.

### Preflight

Before registering the service the installer runs `Test-ServiceModePreflight`: it resolves the
HTTPS certificate, confirms the port is free (accounting for a site being migrated away from IIS),
and validates the service account. Any failure aborts before the service is created.

### Migrating an existing IIS install to Service mode

Switching an IIS install to `-HostingMode Service` is a deliberate operator choice (never an
automatic upgrade side effect). When detected, the installer tears down the IIS site and app pool
after preflight passes, then registers the service against the same port.

### Manage the service

```powershell
Get-Service PassReset
Start-Service PassReset ; Stop-Service PassReset
# Health check:
Invoke-WebRequest https://localhost/api/health -UseBasicParsing
```

---

## Console mode

Runs the host in the foreground — useful for debugging, non-IIS hosts, or container-style runs.

```powershell
pwsh -File .\deploy\Install-PassReset.ps1 -HostingMode Console -PublishFolder ".\publish"
# or run the published host directly:
.\PassReset.Web.exe
```

Console mode uses Kestrel and the same `Kestrel:HttpsCert` configuration as Service mode. Stop with
`Ctrl+C`. There is no service registration and no IIS dependency.

---

## Docker

Runs the portal as a container on a Linux host with the LDAP provider. The repository ships a
multi-stage [`Dockerfile`](../Dockerfile) (builds the SPA, publishes the .NET host for Linux,
runs on the ASP.NET runtime image) and a Compose file in [`deploy/docker/`](../deploy/docker/).

```sh
cd deploy/docker
cp passreset.env.example passreset.env            # replace every placeholder
mkdir -p secrets && chmod 700 secrets
printf '%s' '<service-account password>' > secrets/ldap_service_account_password
docker compose up -d --build
docker compose ps                                 # STATUS shows (healthy) once ready
```

Prepare the service account and LDAPS trust first:
[AD-ServiceAccount-LDAP-Setup.md](AD-ServiceAccount-LDAP-Setup.md).

### Defaults the image sets

| Setting | Value | Why |
|---|---|---|
| `ASPNETCORE_ENVIRONMENT` | `Production` | Production error redaction; the debug provider cannot start. |
| `WebSettings__UseDebugProvider` | `false` | Never the debug provider. |
| `PasswordChangeOptions__ProviderMode` | `Ldap` | The only directory adapter on Linux. |
| `PasswordChangeOptions__UseAutomaticContext` | `false` | Turns on validation of the LDAP settings at startup. Do not override it: with `true` a container missing LDAP settings starts instead of exiting. |
| `Kestrel__Endpoints__Https__Url` | `http://+:8080` | Plain HTTP inside the container; TLS ends at the reverse proxy. |
| `WebSettings__EnableHttpsRedirect` | `false` | The proxy, not the portal, redirects to HTTPS. |
| `ASPNETCORE_FORWARDEDHEADERS_ENABLED` | `true` | Client IP comes from `X-Forwarded-For` (rate limiting, SIEM). |
| `AdminSettings__Enabled` | `false` | No admin listener. |
| `PASSRESET_SECRETS_DIR` | `/run/secrets` | Reads Docker / Compose secret files (see below). |

### Required settings

The container **stops at startup** (non-zero exit code) and logs `PassReset configuration
validation failed at startup: …`, naming each missing key, unless all of these are set:

| Setting | Source |
|---|---|
| `PasswordChangeOptions__LdapHostnames__0` | `passreset.env` |
| `PasswordChangeOptions__BaseDn` | `passreset.env` |
| `PasswordChangeOptions__ServiceAccountDn` | `passreset.env` |
| `PasswordChangeOptions__ServiceAccountPassword` | secret file `secrets/ldap_service_account_password` |

Any other key in [appsettings-Production.md](appsettings-Production.md) can be set in
`passreset.env` as `Section__Key` (array items as `Section__Key__0`).

### Secrets

Secrets come only from the environment or from secret files, one setting per file. With
`PASSRESET_SECRETS_DIR` set, the portal reads every file in that directory as one setting: the
file name is the setting's environment-variable name and the content is the value. Compose
mounts each secret under `/run/secrets/<target>`, so the shipped `compose.yaml` maps
`secrets/ldap_service_account_password` to `PasswordChangeOptions__ServiceAccountPassword`. Add
other secrets the same way (for example target `SmtpSettings__Password`). An environment variable
with the same name wins over a secret file. Keep `passreset.env` free of passwords;
`deploy/docker/passreset.env` and `deploy/docker/secrets/` are git-ignored.

### Hardening

`compose.yaml` runs the container as the image's non-root `app` user (UID 1654) with a
read-only root filesystem, all Linux capabilities dropped, `no-new-privileges`, and a 64 MB
`tmpfs` on `/tmp`. The image's `HEALTHCHECK` calls `GET /api/health` every 30 s; `docker compose
ps` shows `(healthy)` when the directory is reachable (see
[appsettings-Production.md](appsettings-Production.md) for `HealthCheckSettings`). Logs go to
stdout (`docker compose logs`).

### Volumes

| Volume | Mount | Content |
|---|---|---|
| `keys` | `/var/lib/passreset/keys` | ASP.NET data-protection keys. Keep it across upgrades. On Linux the keys are stored unencrypted (the startup log warns about this), so restrict access to the volume. |
| `brand` | `/var/lib/passreset/brand` | Logo and favicon served under `/brand/` (`ClientSettings__Branding__LogoFileName`, `…__FaviconFileName`). |

### Reverse proxy and TLS

`compose.yaml` publishes the portal on `127.0.0.1:8080` only. Run a TLS-terminating reverse proxy
on the same host and forward to it, passing the client address:

```nginx
server {
    listen 443 ssl;
    server_name passreset.example.invalid;
    ssl_certificate     /etc/ssl/passreset/fullchain.pem;
    ssl_certificate_key /etc/ssl/passreset/privkey.pem;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host              $host;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

The portal trusts `X-Forwarded-For` from whoever connects to port 8080, so only the proxy may
reach that port. If the proxy runs in another container, put both on a private Compose network
and remove the `ports:` entry instead of publishing 8080.

---

## Configuration & secrets (all modes)

- Full key reference: [appsettings-Production.md](appsettings-Production.md).
- Secret handling (env vars / encrypted store): [Secret-Management.md](Secret-Management.md).
- Optional loopback admin UI for browser-based config editing: [Admin-UI.md](Admin-UI.md).
- AD service-account delegation: [AD-ServiceAccount-Setup.md](AD-ServiceAccount-Setup.md)
  (Windows) / [AD-ServiceAccount-LDAP-Setup.md](AD-ServiceAccount-LDAP-Setup.md) (cross-platform LDAP).

---

*For the detailed IIS walkthrough, see [IIS-Setup.md](IIS-Setup.md). For non-Windows / LDAP
hosting, see [AD-ServiceAccount-LDAP-Setup.md](AD-ServiceAccount-LDAP-Setup.md).*
