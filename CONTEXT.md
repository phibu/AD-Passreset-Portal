# PassReset

A self-service portal for Active Directory password operations. Users authenticate against AD and manage their own password without help-desk involvement.

## Language

**Password Change**:
An authenticated user supplies their current password and a new one; the portal binds to AD and changes *their own* password. The existing core flow.
_Avoid_: Reset (a Change is not a Reset — see below), update

**Password Reset**:
A user who has *forgotten* their password regains access via identity-proofing (a second factor), with the portal setting the password through a privileged path rather than the user authenticating with a current password. **Out of scope for v2.x; targeted for v3.0.** The product name anticipates this capability; the current product does not implement it.
_Avoid_: Recovery, forgot-password (use "Reset")

**Status Check**:
An authenticated, read-only interaction: the user binds with their current password and sees their password **expiry status** and the **live AD password policy**, without changing anything. New in v2.1. Scoped to expiry + policy (not full account state such as lockout or group membership). Served by a dedicated `/api/status` endpoint that reuses the change flow's authenticated bind, its enumeration-safe failure handling (generic response, except the approaching-lockout warning and the portal-lockout message, which an unknown username also gets; precise codes kept only in SIEM), and its rate-limit + reCAPTCHA protections. Expiry is the per-user *resolved* value (`msDS-UserPasswordExpiryTimeComputed`), degrading to the domain default — with a stated caveat — when that attribute is unreadable.
_Avoid_: Account status, password status, lookup

**Status view**:
The screen that presents a Status Check result. In v2.1 it is the portal's landing screen, with Password Change offered as an action from it.

**Identity-Proofing**:
Proving a user's identity *without* their current password (e.g. email/SMS OTP, security questions, authenticator). The hard core of Password Reset. Does not exist in the codebase and is **not built in v2.x**.
_Avoid_: 2FA, MFA, second factor (those name mechanisms; "Identity-Proofing" names the capability)

**Provider Mode**:
The selector (`Auto` | `Windows` | `Ldap`) that decides which directory adapter backs a Change: the Windows `System.DirectoryServices.AccountManagement` path or the cross-platform `System.DirectoryServices.Protocols` LDAP path. `Auto` picks Windows on Windows, LDAP elsewhere.

## Provider Seams

The portal's interaction with Active Directory is exposed as three distinct responsibilities, each its own seam. A single directory adapter (chosen by [[Provider Mode]]) satisfies all three. Both credentialed seams (Change and Status) go through the lockout decorator, which keeps one per-account counter for both (ADR-0002); only the Change seam also gets Local Policy and Change Eligibility.

**Password Changer**:
The credentialed write path: authenticate the user and change their own password. Wrapped by the lockout, Change Eligibility and Local Policy decorators.
_Avoid_: PasswordChangeProvider (that is one adapter, not the seam)

**Password Status Reader**:
The credentialed read path serving a Status Check: authenticate and return resolved expiry plus the effective AD password policy. Never mutates the directory. Wrapped by the lockout decorator: a wrong current password or an unknown username counts toward the same portal lockout as a Password Change, and a successful read does not reset it (ADR-0002, ADR-0003).
_Avoid_: status provider, policy provider

**Directory User Reader**:
The unauthenticated read path used by side-effects (the password-changed email and the expiry-notification background service): resolve a user's email, enumerate a group's members, read the domain maximum password age. Reads directory facts without binding as the user.
_Avoid_: user lookup, directory query

**Local Policy**:
Offline password-validation rules applied *before* the AD round-trip: banned-word substring matching and an offline Pwned (HaveIBeenPwned) SHA-1 lookup against operator-supplied files. A validation layer, not a credential store.
_Avoid_: Local password database, local DB (the implementation stores no credentials despite the historical phase name "local-password-db")

**Change Eligibility**:
The provider-neutral rules a Password Change must pass *before* the directory write, the same for every [[Provider Mode]]. It has two rule sets, and they run at different points:

- **Account rules**: group allow/deny (`RestrictedAdGroups` wins over `AllowedAdGroups`), `AllowOnGroupCheckFailure`, which decides only the case where the adapter could not read the user's groups (fail-closed by default), and the minimum password age (`EnforceMinimumPasswordAge`: a change before the domain `minPwdAge` has elapsed since `pwdLastSet` returns `PasswordTooRecentlyChanged`; a user with no `pwdLastSet`, the must-change flag, is exempt). They depend on account state, so they run *inside* the adapter, after it has verified the current password and before the write (ADR-0004): a caller with a wrong password always gets the wrong-password result, never an account-rule result. The adapter only supplies the facts (readers for the user's group names, which report "lookup failed" on a fault, for `pwdLastSet` and for the effective `minPwdAge`) and calls the provider-neutral evaluator `IAccountEligibility` in `PassReset.Common.ChangeEligibility` once; it holds no decision logic. The evaluator reads the groups only when a group rule is configured, and the password age only when the minimum-age rule is on. AD still enforces `minPwdAge` on the write, and the adapter classifies that rejection as `PasswordTooRecentlyChanged` too.
- **Password rules**: the new password must be at least the AD minimum length (from the cached effective policy; skipped when the policy is unreadable, because AD enforces it on the write anyway) and not in the online HaveIBeenPwned corpus. `FailOpenOnPwnedCheckUnavailable` decides only the case where the HIBP API is unreachable; a confirmed breach is always rejected. They run *before* the directory call, in a decorator on the [[Password Changer]] seam, inside both [[Local Policy]] and the lockout decorator: a locked-out account gets the lockout response first, and an eligibility rejection never counts toward the lockout. Directory adapters do not repeat the password rules. The debug provider is not a Provider Mode and skips both rule sets.
_Avoid_: password validation, HIBP check (names one rule, not the step)

**Change Flow**:
The full server-side sequence a Password Change request runs through *above* the [[Password Changer]] seam: minimum-distance check, reCAPTCHA gate, the credentialed change itself, [[Error Redaction]], and the SIEM audit emitted at each decision point. It also names the notification *intent* (a successful change should be emailed) without performing the send. A deep module owning this sequence, distinct from the controller that adapts it to HTTP and from the [[Password Changer]] that performs the directory write. A Status Check shares the same preamble but is a *read*, not a Change — it is a separate flow ([[Status Check Flow]]), not a mode of this one. The attempt-started SIEM event marks the *start of the flow*, which begins only after the controller's framework-bound field validation passes; a request that fails that validation is audited as a validation failure, never as a started attempt.
_Avoid_: orchestrator, pipeline, handler, password service

**Status Check Flow**:
The full server-side sequence a [[Status Check]] request runs through *above* the [[Password Status Reader]] seam: reCAPTCHA gate, the authenticating read, [[Error Redaction]], and the SIEM audit emitted at each decision point. A sibling of the [[Change Flow]], not a mode of it: it shares the same preamble (the reCAPTCHA gate settings, the Error Redaction seam, and the one error-code → SIEM event mapping) but has no minimum-distance check and no notification intent, and it never writes. A deep module distinct from the controller that adapts it to HTTP. Like the Change Flow, it begins only after the controller's framework-bound field validation passes; a request that fails that validation is audited by the controller as a validation failure.
_Avoid_: status handler, status service, status mode (of the Change Flow)

**Error Redaction**:
The enumeration-safety rule that decides whether a precise failure code may reach the client or must collapse to a generic one (STAB-013): `InvalidCredentials` and `UserNotFound` leak whether a username exists in AD and are redacted in production; portal-lockout codes leak only per-account throttling state and are *not* redacted. SIEM granularity is preserved independently of what the client sees. A seam: the rule lives behind one interface, decoupled from the hosting concept ("are we in production?") that triggers it.
_Avoid_: error handler, error filter, sanitizer (it neither handles nor sanitizes; it redacts enumeration vectors)

**Form Validation** (frontend):
The pure, synchronous client-side check that runs before a Change is submitted: required fields, username format (per [[Provider Mode]]'s allowed attributes), new-password match, and minimum Levenshtein distance from the current password. Lives beside the component, not inside it: a pure function taking the four field values plus a flat settings subset (compiled regexes, allowed attributes, `useEmail`, `minimumDistance`, message strings) and returning field-keyed errors. Regex *compilation* (with bad-pattern-disables-the-check guarding) stays in the component; the validator receives already-compiled `RegExp` objects.
_Avoid_: form validator (names the function, not the concept), client validation

**Server-Error Mapping** (frontend):
The pure translation of an AD/server `ApiResult.errors` list into the same field-keyed errors shape that [[Form Validation]] produces. Buckets each error by its `fieldName` and renders its message via the existing per-code `errorMessage` switch. Purely a mapping: the *side effects* it currently triggers inline — notably setting the approaching-lockout banner flag — stay in the component, which derives them from the same error list (e.g. `errors.some(e => e.code === ApproachingLockout)`).
_Avoid_: error handler (it handles nothing; it maps)

**Clipboard Generation** (frontend):
The lifecycle around a generated password being copied to the clipboard and auto-cleared after a countdown. Owned by a dedicated hook that holds the countdown remaining, the lifecycle state (`idle | counting | cleared | cancelled`), the schedule handle, and the unmount cleanup — exposing `copyAndSchedule(pwd)` and `cancel()`. Its boundary is the *clipboard*, not password generation: choosing/filling the new password and toggling field visibility remain the component's job (it calls `copyAndSchedule` after filling the fields). Submitting a Change supersedes a pending clear, so the component calls `cancel()` on submit.
_Avoid_: generate hook, useGenerate (names a wider flow than the hook owns)

## Installer

**Install Plan**:
What `deploy/Install-PassReset.ps1` will do on this machine, decided before it changes anything: hosting mode (IIS / Service / Console), fresh install vs upgrade, reconfigure or downgrade (and so whether to back up, mirror files and ask for confirmation), config sync mode, the site's HTTP port and what to do about a port-80 conflict, and which certificate backs HTTPS plus whether the HTTP binding is kept or removed. One pure resolver (`Resolve-InstallPlan`) builds it from the installer parameters plus the detected machine state (existing site or pool, installed and incoming versions, live config, sites on port 80, a free alternate port, redirected input). It does no I/O and never prompts: a choice that needs the operator comes back pending (`HostingMode` empty, `ConfigSyncMode = 'Prompt'`, `HttpPortConflict = 'Prompt'`) and the main flow asks where it always asked. The main flow detects, resolves, then acts on the plan; it does not decide inline.
_Avoid_: install options, install config, installer state (state is the input; the plan is the decision)
