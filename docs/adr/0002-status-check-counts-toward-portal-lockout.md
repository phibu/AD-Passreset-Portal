# Status Check counts toward the portal lockout

Status: accepted

## Decision

A **Status Check** authenticates with the user's current password, the same AD bind as a **Password Change**. From now on, a wrong current password on a Status Check counts toward the same per-account portal lockout counter as a wrong current password on a Password Change. Once the account reaches the threshold, both the Status Check and the Password Change return `PortalLockout` without contacting AD, and the SIEM receives the same `PortalLockout` event from both paths.

A successful Status Check does **not** reset the counter. Only a successful Password Change resets it, as before.

`LockoutPasswordChangeProvider` decorates both the Password Changer and the Password Status Reader seams and keeps one counter for both. Only the Password Changer also gets Local Policy.

## Why this is recorded

It changes what a read-only check is allowed to do: a read can now lock the user out of the portal. A future reader who sees a "read-only" endpoint trip a lockout will wonder why.

## Considered options

- **Status reads stay uncounted** (rejected). The Status Check would remain a credential-checking endpoint protected only by per-IP rate limiting and reCAPTCHA, with no per-account limit. Password guesses against one account from many IPs would never hit the portal lockout, and every guess would still burn the account's AD bad-password count.
- **Separate counter for Status Checks** (rejected). Two counters double the number of guesses before a lockout, and the user sees two different lockout states for one account.
- **Shared counter, success on a Status Check resets it** (rejected). A Status Check would become a second reset path. Keeping the reset on the Change path only means a Status Check can never weaken the Change path's protection.
- **Shared counter, no reset on Status Check success** (chosen).

## Consequences

- A user who mistypes their password on the Status view can lock themselves out of the portal (for the `PortalLockoutWindow`) before they reach the Change form. Accepted: this is the same protection the Change form had.
- The status endpoint now returns `ApproachingLockout` and `PortalLockout`, but the Status view still collapses every failure into its one generic message. It does not show a lockout warning. Showing one is a separate UI change. *Done: the Status view now shows the same approaching-lockout warning and portal-lockout message as the Change form; every other failure keeps the generic message. Since ADR-0003 an unknown username gets the same lockout sequence, so these texts do not reveal whether an account exists.*
- After a correct Status Check, earlier failures in the window still count. A user with 2 failures and a threshold of 3 who then checks status successfully gets `ApproachingLockout` on the next wrong password.
- Only `InvalidCredentials` counts. Other status failures (for example `UserNotFound`) do not increment the counter, the same as on the Change path. *Superseded by ADR-0003: `UserNotFound` now counts too, on both paths.*
- `PortalLockoutThreshold = 0` still disables the lockout on both paths.
