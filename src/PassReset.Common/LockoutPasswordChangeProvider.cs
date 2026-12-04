using System.Collections.Concurrent;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace PassReset.Common;

/// <summary>
/// Exposes lockout diagnostics for health monitoring.
/// Only the active entry count is exposed — no usernames or per-entry details.
/// </summary>
public interface ILockoutDiagnostics
{
    /// <summary>Number of active (non-expired) lockout entries.</summary>
    int ActiveEntries { get; }
}

/// <summary>
/// Decorator around both credentialed seams, <see cref="IPasswordChanger"/> and
/// <see cref="IPasswordStatusReader"/>, that tracks ONE per-username credential failure
/// count for both (ADR-0002) and blocks requests before they reach Active Directory
/// once the portal lockout threshold is reached.
///
/// This prevents both accidental self-lockout (AD lockout from repeated typos) and
/// targeted lockout attacks (an attacker burning the AD bad-password quota for a victim).
/// The counter is keyed on the normalised username (SAM part only, lowercase), so it is
/// effective regardless of how the caller formats the input or which IP they use.
///
/// Threshold semantics (example: threshold = 3):
///   failures 1–2  → request is passed through to the inner provider
/// A failure is <see cref="ApiErrorCode.InvalidCredentials"/> or <see cref="ApiErrorCode.UserNotFound"/>:
/// an unknown username counts like a wrong password, so the lockout codes do not reveal
/// whether an account exists.
///
///   failure  3    → inner provider is called; on a failure the response is
///                   upgraded to <see cref="ApiErrorCode.ApproachingLockout"/> to signal
///                   the UI to show a warning banner ("next attempt will lock you out")
///   failure  4+   → <see cref="ApiErrorCode.PortalLockout"/> is returned immediately
///                   without contacting AD
///
/// The lockout window is <em>absolute</em>: the expiry is fixed at the time of the first
/// failure and is never reset by subsequent failures within the window. This prevents an
/// attacker from keeping the counter perpetually alive by spacing attempts just under the
/// window boundary.
///
/// Set <see cref="PasswordChangeOptions.PortalLockoutThreshold"/> to 0 to disable.
///
/// <b>IIS deployment note:</b> Lockout state is held in-process memory and is lost on
/// application pool recycle. The IIS app pool <c>MaxProcesses</c> must remain at 1
/// (the default) to ensure consistent lockout enforcement. If multiple worker processes
/// are used, each maintains an independent counter, effectively multiplying the lockout
/// threshold.
///
/// <b>Memory bound:</b> a timer sweeps the store every 5 minutes. It removes expired entries;
/// above <see cref="SoftCap"/> entries it also evicts live entries <em>below</em> the threshold,
/// oldest first, down to 75% of the cap. It never evicts a locked entry inside its window. At
/// <see cref="HardCap"/> entries, a failure for a username without an entry is not stored.
/// </summary>
public sealed class LockoutPasswordChangeProvider : IPasswordChanger, IPasswordStatusReader, ILockoutDiagnostics, IDisposable
{
    private const string CacheKeyPrefix = "portal_lockout:";

    /// <summary>Entry count above which a sweep starts to evict live entries.</summary>
    internal const int SoftCap = 10_000;

    /// <summary>
    /// Upper bound on stored entries (about 100 bytes each, so roughly 10 MB). At the bound a
    /// failure for a username without an entry first triggers an inline sweep (at most once per
    /// <see cref="CapSweepInterval"/>); only if the store is still full is that failure not stored.
    /// Existing entries keep counting. Concurrent new usernames can overshoot the bound by a few
    /// entries; it is a memory bound, not an exact limit.
    /// </summary>
    internal const int HardCap = 100_000;

    /// <summary>Minimum time between two inline sweeps triggered by the hard cap.</summary>
    internal static readonly TimeSpan CapSweepInterval = TimeSpan.FromSeconds(10);

    // Thread-safe counter store: key → (failure count, absolute expiry).
    // AddOrUpdate makes each increment atomic; the hard-cap check before it is not (see HardCap).
    private readonly ConcurrentDictionary<string, (int Count, DateTimeOffset Expiry)> _counters
        = new(StringComparer.Ordinal);

    private readonly IPasswordChanger _inner;
    private readonly IPasswordStatusReader _statusInner;
    private readonly PasswordChangeOptions _options;
    private readonly ILogger<LockoutPasswordChangeProvider> _logger;
    private readonly TimeProvider _time;
    private readonly Timer _cleanupTimer;
    private long _lastCapSweepUtcTicks = DateTimeOffset.MinValue.UtcTicks;

    /// <summary>Wraps both credentialed seams of one adapter with one shared counter.</summary>
    /// <param name="inner">The Password Changer to protect.</param>
    /// <param name="statusInner">The Password Status Reader to protect with the SAME counter (ADR-0002).</param>
    /// <param name="options">Threshold and window.</param>
    /// <param name="logger">Logger.</param>
    /// <param name="timeProvider">Clock for the lockout window; defaults to the system clock.</param>
    public LockoutPasswordChangeProvider(
        IPasswordChanger inner,
        IPasswordStatusReader statusInner,
        IOptions<PasswordChangeOptions> options,
        ILogger<LockoutPasswordChangeProvider> logger,
        TimeProvider? timeProvider = null)
    {
        _inner       = inner;
        _statusInner = statusInner;
        _options     = options.Value;
        _logger      = logger;
        _time        = timeProvider ?? TimeProvider.System;

        // Sweep every 5 minutes: expired entries, then (above SoftCap) entries below the threshold.
        _cleanupTimer = new Timer(_ => SweepEntries(), null,
            TimeSpan.FromMinutes(5), TimeSpan.FromMinutes(5));
    }

    public void Dispose() => _cleanupTimer.Dispose();

    /// <inheritdoc />
    public int ActiveEntries => _counters.Count(kvp => _time.GetUtcNow() < kvp.Value.Expiry);

    /// <inheritdoc />
    public async Task<ApiErrorItem?> PerformPasswordChangeAsync(string username, string currentPassword, string newPassword)
    {
        if (IsLockedOut(username))
            return new ApiErrorItem(ApiErrorCode.PortalLockout);

        var result = await _inner.PerformPasswordChangeAsync(username, currentPassword, newPassword);

        if (_options.PortalLockoutThreshold > 0)
        {
            if (IsCountedFailure(result?.ErrorCode))
            {
                if (RecordFailure(username))
                    return new ApiErrorItem(ApiErrorCode.ApproachingLockout);
            }
            else if (result is null)
            {
                // Successful password change — reset the counter immediately.
                // A successful Status Check does NOT reset (ADR-0002).
                _counters.TryRemove(BuildCacheKey(username), out _);
            }
        }

        return result;
    }

    /// <summary>
    /// Status Check path (ADR-0002): a wrong current password counts toward the same
    /// per-account counter as a Password Change, and a locked account gets
    /// <see cref="ApiErrorCode.PortalLockout"/> without a bind. Success leaves the counter alone.
    /// </summary>
    /// <param name="username">The username.</param>
    /// <param name="currentPassword">The current password.</param>
    /// <returns>The inner reader's status, or a failed status carrying a lockout code.</returns>
    public async Task<PasswordStatus> GetUserPasswordStatusAsync(string username, string currentPassword)
    {
        if (IsLockedOut(username))
            return PasswordStatus.Failed(ApiErrorCode.PortalLockout);

        var status = await _statusInner.GetUserPasswordStatusAsync(username, currentPassword);

        if (_options.PortalLockoutThreshold > 0
            && IsCountedFailure(status.FailureCode)
            && RecordFailure(username))
        {
            return PasswordStatus.Failed(ApiErrorCode.ApproachingLockout);
        }

        return status;
    }

    /// <inheritdoc />
    public Task<PasswordPolicy?> GetEffectivePasswordPolicyAsync() =>
        _statusInner.GetEffectivePasswordPolicyAsync();

    // ─── Private helpers ──────────────────────────────────────────────────────

    /// <summary>
    /// A credential failure that counts toward the lockout. <see cref="ApiErrorCode.UserNotFound"/>
    /// counts like <see cref="ApiErrorCode.InvalidCredentials"/>, so an unknown username gets the
    /// same ApproachingLockout / PortalLockout sequence as a real account and the lockout codes
    /// (which Error Redaction does not redact) do not reveal whether an account exists.
    /// </summary>
    private static bool IsCountedFailure(ApiErrorCode? code) =>
        code is ApiErrorCode.InvalidCredentials or ApiErrorCode.UserNotFound;

    /// <summary>True when the account has reached the threshold inside the current window.</summary>
    private bool IsLockedOut(string username)
    {
        var threshold = _options.PortalLockoutThreshold;
        if (threshold <= 0)
            return false;

        if (_counters.TryGetValue(BuildCacheKey(username), out var entry)
            && _time.GetUtcNow() < entry.Expiry
            && entry.Count >= threshold)
        {
            _logger.LogWarning(
                "Portal lockout active for {Username} — {Count}/{Threshold} failures in window, AD not contacted",
                LogSanitizer.ForLog(username), entry.Count, threshold);
            return true;
        }

        return false;
    }

    /// <summary>
    /// Counts one wrong-password failure. Returns true on the attempt that hits the threshold
    /// exactly: the *next* attempt will be blocked, so "one more attempt will lock you out" is accurate.
    /// </summary>
    private bool RecordFailure(string username)
    {
        var threshold = _options.PortalLockoutThreshold;
        var newCount = IncrementCounter(BuildCacheKey(username), _time.GetUtcNow());

        _logger.LogWarning(
            "Portal failure counter for {Username}: {Count}/{Threshold}",
            LogSanitizer.ForLog(username), newCount, threshold);

        return newCount == threshold;
    }

    /// <summary>
    /// Atomically increments the failure counter for <paramref name="key"/>.
    /// The expiry is set once on the <em>first</em> failure and never extended,
    /// making the lockout window absolute rather than sliding.
    /// If the existing entry has already expired it is treated as a fresh start.
    /// </summary>
    private int IncrementCounter(string key, DateTimeOffset now)
    {
        var window = _options.PortalLockoutWindow;

        // Hard upper bound on memory. At the cap, a new username first triggers a throttled
        // inline sweep, so it is still counted while entries below the threshold can be evicted.
        // Only when locked entries fill the store is the failure not stored. Existing entries
        // (including every active lockout) always keep counting.
        if (!_counters.ContainsKey(key) && _counters.Count >= HardCap)
        {
            if (TryStartCapSweep(now))
                SweepEntries();

            if (_counters.Count >= HardCap)
            {
                _logger.LogWarning(
                    "Lockout store is at its hard cap ({Cap}); a failure for a new username was not counted",
                    HardCap);
                return 0;
            }
        }

        var (newCount, _) = _counters.AddOrUpdate(
            key,
            addValueFactory:    _ => (1, now + window),
            updateValueFactory: (_, existing) =>
                now >= existing.Expiry
                    ? (1, now + window)                              // window expired — start fresh
                    : (existing.Count + 1, existing.Expiry));        // keep original expiry (absolute window)

        return newCount;
    }

    /// <summary>True for at most one caller per <see cref="CapSweepInterval"/>.</summary>
    private bool TryStartCapSweep(DateTimeOffset now)
    {
        var last = Interlocked.Read(ref _lastCapSweepUtcTicks);
        if (now.UtcTicks - last < CapSweepInterval.Ticks)
            return false;
        return Interlocked.CompareExchange(ref _lastCapSweepUtcTicks, now.UtcTicks, last) == last;
    }

    /// <summary>
    /// Normalises the username to a SAM-like key for consistent cache lookups
    /// regardless of how the caller formatted the input
    /// (bare: <c>jdoe</c>, UPN: <c>jdoe@corp.com</c>, NetBIOS: <c>CORP\jdoe</c>).
    /// Must stay in sync with <c>FindBySamAccountName</c> in <c>PasswordChangeProvider</c>.
    /// </summary>
    internal static string BuildCacheKey(string username)
    {
        var normalised = username.Trim().ToLowerInvariant();
        normalised = normalised.Contains('\\') ? normalised[(normalised.IndexOf('\\') + 1)..] :
                     normalised.Contains('@')  ? normalised[..normalised.IndexOf('@')]          :
                     normalised;
        return CacheKeyPrefix + normalised;
    }

    /// <summary>
    /// One eviction sweep, run by the timer every 5 minutes and (throttled) at the hard cap;
    /// internal for tests.
    /// </summary>
    internal void SweepEntries()
    {
        var now = _time.GetUtcNow();
        var expired = 0;
        var evicted = 0;

        _logger.LogDebug("lockout-eviction: sweep-start active={Active}", _counters.Count);

        // Phase 1: remove expired entries. Value-matched, so an entry that restarted its count
        // during the sweep is kept.
        foreach (var kvp in _counters)
        {
            if (now >= kvp.Value.Expiry && _counters.TryRemove(kvp))
                expired++;
        }

        // Phase 2: over the soft cap, evict live entries BELOW the threshold, oldest first, down
        // to 75% of the cap. A locked entry (at or above the threshold, inside its window) is
        // never evicted: evicting it would unlock the account early.
        var count = _counters.Count;
        if (count > SoftCap)
        {
            var threshold = _options.PortalLockoutThreshold;
            var candidates = _counters
                .Where(kvp => kvp.Value.Count < threshold)
                .OrderBy(kvp => kvp.Value.Expiry)
                .Take(count - SoftCap * 3 / 4)
                .ToList();

            // Value-matched removal: an entry that reached the threshold after it was
            // selected no longer matches and is kept.
            foreach (var kvp in candidates)
            {
                if (_counters.TryRemove(kvp))
                    evicted++;
            }

            var remaining = _counters.Count;
            _logger.LogWarning(
                "Lockout store had {Count} entries (soft cap {Cap}); evicted {Evicted} entries below the threshold, {Remaining} remain",
                count, SoftCap, evicted, remaining);

            if (remaining > SoftCap)
            {
                _logger.LogWarning(
                    "Lockout store still holds {Remaining} entries after eviction (soft cap {Cap}): locked entries are kept until their window ends",
                    remaining, SoftCap);
            }
        }

        if (expired + evicted > 0)
            _logger.LogDebug("lockout-eviction: removed {Expired} expired and {Evicted} below-threshold entries", expired, evicted);
    }
}
