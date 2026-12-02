# Known Limitations

This document lists known constraints and design trade-offs in PassReset. These are intentional decisions, not bugs.

## Platform

- **Windows provider is Windows-only**: The Windows directory adapter (`PassReset.PasswordProvider`) uses `System.DirectoryServices.AccountManagement` and targets `net10.0-windows`. On Linux and macOS the web host builds for plain `net10.0` without it, and only the LDAP provider is available (`ProviderMode` `Ldap`, or `Auto`, which resolves to `Ldap` there). CI builds and tests on `windows-latest` and, for the cross-platform projects (`src/PassReset.CrossPlatform.slnf`), on `ubuntu-latest`.

## Deployment

- **Single-instance only**: Portal lockout state is held in an in-process `ConcurrentDictionary`. The IIS app pool `MaxProcesses` must remain at 1 (the default). If multiple worker processes or load-balanced instances are used, each maintains independent lockout counters, effectively multiplying the lockout threshold.

- **State lost on recycle**: IIS app pool recycles (default: every 29 hours) reset all lockout counters. An attacker who can predict the recycle schedule could time brute-force attempts to bypass lockout. AD's own lockout policy provides a backstop.

- **Bounded lockout store**: The lockout store holds at most 100,000 entries (about 10 MB). Above 10,000 entries, the 5-minute sweep evicts entries that are still below the threshold, oldest first, so a flood of failures can reset a partial count. It never evicts an active lockout. At 100,000 entries, a failure for a username that has no entry runs the sweep inline (at most once every 10 seconds); only if locked entries fill the store is that failure not counted. See [ADR-0003](adr/0003-portal-lockout-counting-and-store-bounds.md).

- **No zero-downtime deployment**: The installer stops the IIS site during file copy and restarts it after. There is a brief interruption during upgrades. For zero-downtime, a load balancer with two servers would be needed.

## Authentication

- **No multi-factor authentication**: The portal authenticates users by their current AD password only. There is no MFA challenge. Organizations requiring MFA for password changes should place the portal behind an MFA-aware reverse proxy or VPN.

- **No self-service account unlock**: The portal can only change passwords, not unlock locked accounts. Account unlock requires IT helpdesk intervention or a separate tool.

- **No passwordless authentication**: Users must know their current password to change it. If a user has forgotten their password entirely, they need helpdesk assistance.

- **STAB-013 wire-vs-SIEM divergence**: In Production, the API collapses `InvalidCredentials` and `UserNotFound` error responses to `ApiErrorCode.Generic` (0) on the wire to resist account-enumeration. SIEM events retain the granular distinction (one shared mapping, `SiemEventMapping.FromErrorCode`, used by both the Password Change and the Status Check) so SOC operators can still triage the two failure modes from syslog alone. In Development/Test environments, specific codes are preserved for debugging (D-03).

- **The current password is verified with a logon before a change**: Both modes check the current password with a logon to the domain controller (Windows: a network logon; LDAP: a user bind) before the change. An account that cannot log on to the domain controller (for example because of logon hours or a workstation restriction) cannot change its password through the portal. An expired password or one that must change at next logon still passes. Because the logon runs first, a wrong password costs one AD bad-password count even for an account that a group or minimum-age rule would block. See [ADR-0004](adr/0004-change-check-order.md).

- **Response timing can differ between unknown and real accounts**: An unknown username and a real account get the same portal lockout sequence (ADR-0003). The time to answer can still differ, because a real account needs a bind and an unknown one fails at the lookup. The portal does not equalise response times.

## Password Policy

- **Fine-Grained Password Policies (FGPP/PSO)**: The portal reads `minPwdLength` and `minPwdAge` from the domain-level Default Domain Policy. If the organization uses Fine-Grained Password Policies (Password Settings Objects), the domain-level values may not match the effective policy for a specific user. AD itself enforces the correct policy during `ChangePassword()`, so the portal will still reject non-compliant passwords — but the pre-validation message may reference the wrong minimum length. The pre-validation minimum length comes from the cached domain policy (refreshed hourly), so a change to `minPwdLength` can take up to an hour to show in the pre-check; AD enforces the new value on the write at once.

- **Password history enforcement via SetPassword fallback**: When `AllowSetPasswordFallback: true` is enabled (non-default), the administrative `SetPassword` API may bypass AD password history enforcement, allowing users to reuse previous passwords. This fallback is disabled by default. It runs only for an unclassified ChangePassword error: a minimum-age rejection or a wrong current password never reaches it.

## Networking

- **Rate limiting is per-IP**: Users behind a shared NAT or corporate proxy share the same rate limit bucket (5 requests / 5 minutes). In large offices with hundreds of users behind one public IP, legitimate users may occasionally hit the rate limit.

- **HIBP API dependency**: The HaveIBeenPwned breach check requires outbound HTTPS to `api.pwnedpasswords.com`. If the server cannot reach this endpoint (firewall, DNS failure), the behavior depends on the `FailOpenOnPwnedCheckUnavailable` setting (default: block the password change).

- **reCAPTCHA dependency**: When reCAPTCHA is enabled, the server must reach `www.google.com/recaptcha/api/siteverify`. The client browser must also load scripts from `google.com` and `gstatic.com`.

## Monitoring

- **No built-in APM**: The application has no Application Performance Monitoring integration (no Application Insights, Prometheus, or OpenTelemetry). Monitoring relies on IIS logs, the health endpoint, and SIEM syslog integration.

- **No persistent log storage by default**: Application logs go to the ASP.NET Core console logger. In IIS in-process hosting, these are captured by `stdout` logging (disabled by default in `web.config`). For persistent logs, enable stdout logging or configure a file logging provider.

## Frontend

- **No manual theme toggle**: Dark mode follows the operating system's `prefers-color-scheme` setting. Users cannot override this within the application.

- **No client-side routing**: The application is a single-page form with no URL-based navigation. The SPA fallback serves `index.html` for all non-API routes.

- **zxcvbn library is unmaintained**: The password strength meter uses `zxcvbn` v4.4.2 (last updated 2017). It has no known CVEs but is no longer receiving updates. A migration to `@zxcvbn-ts/core` is a future consideration.
