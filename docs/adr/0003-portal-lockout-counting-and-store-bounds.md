# Portal lockout counting and store bounds

Status: accepted

## Decision

The portal lockout counts a failure for an unknown username (`UserNotFound`) the same as a wrong current password (`InvalidCredentials`), on both the Password Change and the Status Check. An unknown username therefore gets the same `ApproachingLockout` / `PortalLockout` sequence as a real account. Error Redaction does not redact the lockout codes, so this is what keeps them from showing whether an account exists. The SIEM still receives the precise code (`UserNotFound` or `InvalidCredentials`) for each failure below the threshold.

The in-memory lockout store is bounded in 2 steps:

- **Soft cap (10,000 entries).** The 5-minute sweep removes expired entries first. If the store is still above the soft cap, it evicts live entries *below* the threshold, oldest first, down to 75% of the cap. It never evicts a locked entry (at or above the threshold, inside its window). If locked entries alone exceed the soft cap, the sweep logs a warning and keeps them.
- **Hard cap (100,000 entries, about 10 MB).** At the hard cap, a failure for a username that has no entry runs the sweep inline (at most once every 10 seconds), so it is still counted while entries below the threshold can be evicted. Only when locked entries fill the store is that failure not stored. Existing entries, including every active lockout, always keep counting.

## Why this is recorded

ADR-0002 said "Only `InvalidCredentials` counts". This reverses that line. Counting unknown usernames also means any username creates an entry, so the eviction rule had to change in the same release: the old rule removed the oldest 25% of all entries, and a flood of entries could remove an active lockout.

## Considered options

- **Redact the lockout codes in production** (rejected). The user would lose the "one more attempt will lock you out" warning, and the codes would still differ in timing and SIEM.
- **Count unknown usernames, keep the old eviction** (rejected). A flood of made-up usernames would evict active lockouts.
- **At the hard cap, treat every new username as locked** (rejected). One flood would lock everyone out of the portal.
- **Count unknown usernames, never evict locked entries, hard cap on new entries** (chosen).

## Consequences

- A typo in the username now uses up the lockout budget of that (non-existent) name, the same as a wrong password.
- A flood can still evict entries *below* the threshold, which resets a partial count. Locked entries are safe.
- When locked entries alone fill the hard cap, failures for new usernames are not counted until locked entries expire. Between 2 inline sweeps (10 seconds), a flood that refills the store can also stop new usernames from being counted. The per-IP rate limit and the AD lockout policy remain in place.
- Response timing can still differ between unknown and real accounts (see `docs/Known-Limitations.md`).
