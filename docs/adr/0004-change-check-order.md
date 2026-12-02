# Password Change check order

Status: accepted

## Decision

On a Password Change, a directory adapter verifies the user's current password **before** any account-state check: group membership (`AllowedAdGroups` / `RestrictedAdGroups`), the "user cannot change password" flag, and the minimum password age. It returns `ChangeNotPermitted` or `PasswordTooRecentlyChanged` only to a caller who has proved the password.

- **Windows:** `ValidateUserCredentials` (a network logon) runs right after the user lookup.
- **LDAP:** `ILdapSession.CheckUserPassword` (a user bind on a fresh connection) runs right after the user lookup. A wrong password (LDAP result 49) returns `InvalidCredentials`. A server or transport fault returns `Generic`, so it never counts as a wrong password.
- In both modes, a correct password that has expired or must change at next logon passes the check. These users must still be able to change it.

## Why this is recorded

Error Redaction does not redact `ChangeNotPermitted` and `PasswordTooRecentlyChanged`, and they do not count toward the portal lockout. If an adapter returned them before the password check, they would show an unauthenticated caller that the account exists (ADR-0003 gives an unknown username the same lockout sequence as a real account). A future change to an adapter must keep this order.

## Considered options

- **Redact these codes in production** (rejected). Real users would lose the "change not allowed" and "changed too recently" messages.
- **Verify the password first** (chosen).

## Consequences

- LDAP mode does one more bind for each Password Change.
- A user whom a group or age rule blocks now spends one AD bad-password count on a wrong password, the same as every other user. Before, such a request stopped before AD checked the password.
- An account that cannot log on to the domain controller (logon hours, workstation restriction) cannot change its password through the portal (see `docs/Known-Limitations.md`).
