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
/// Decorator around <see cref="IPasswordChanger"/> that tracks per-username
/// credential failure counts and blocks requests before they reach Active Directory
/// once the portal lockout threshold is reached.
///
/// This prevents both accidental self-lockout (AD lockout from repeated typos) and
/// targeted lockout attacks (an attacker burning the AD bad-password quota for a victim).
/// The counter is keyed on the normalised username (SAM part only, lowercase), so it is
/// effective regardless of how the caller formats the input or which IP they use.
///
/// Threshold semantics (example: threshold = 3):
///   failures 1–2  → request is passed through to the inner provider
///   failure  3    → inner provider is called; on InvalidCredentials the response is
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
/// threshold. A periodic timer evicts expired entries to prevent unbounded memory growth.
/// </summary>
public sealed class LockoutPasswordChangeProvider : IPasswordChanger, IPasswordStatusReader, ILockoutDiagnostics, IDisposable
{
    private const string CacheKeyPrefix = "portal_lockout:";

    // Thread-safe counter store: key → (failure count, absolute expiry).
    // Using ConcurrentDictionary + AddOrUpdate guarantees atomic increment without locks.
    private readonly ConcurrentDictionary<string, (int Count, DateTimeOffset Expiry)> _counters
        = new(StringComparer.Ordinal);

    private readonly IPasswordChanger _inner;
    private readonly IPasswordStatusReader? _statusInner;
    private readonly PasswordChangeOptions _options;
    private readonly ILogger<LockoutPasswordChangeProvider> _logger;
    private readonly TimeProvider _time;
    private readonly Timer _cleanupTimer;

    /// <param name="inner">The Password Changer to protect.</param>
    /// <param name="options">Threshold and window.</param>
    /// <param name="logger">Logger.</param>
    /// <param name="statusInner">
    /// The Password Status Reader to protect with the SAME counter (ADR-0002). Null leaves the
    /// status path unwired: calling it then throws <see cref="InvalidOperationException"/>.
    /// </param>
    /// <param name="timeProvider">Clock for the lockout window; defaults to the system clock.</param>
    public LockoutPasswordChangeProvider(
        IPasswordChanger inner,
        IOptions<PasswordChangeOptions> options,
        ILogger<LockoutPasswordChangeProvider> logger,
        IPasswordStatusReader? statusInner = null,
        TimeProvider? timeProvider = null)
    {
        _inner       = inner;
        _statusInner = statusInner;
        _options     = options.Value;
        _logger      = logger;
        _time        = timeProvider ?? TimeProvider.System;

        // Sweep expired entries every 5 minutes to prevent unbounded dictionary growth.
        _cleanupTimer = new Timer(_ => EvictExpiredEntries(), null,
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
            if (result?.ErrorCode == ApiErrorCode.InvalidCredentials)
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
    public async Task<PasswordStatus> GetUserPasswordStatusAsync(string username, string currentPassword)
    {
        var statusInner = StatusInner;

        if (IsLockedOut(username))
            return Failure(ApiErrorCode.PortalLockout);

        var status = await statusInner.GetUserPasswordStatusAsync(username, currentPassword);

        // Mirror the Status Check Flow: an unauthenticated result with no code is InvalidCredentials.
        if (_options.PortalLockoutThreshold > 0
            && !status.Authenticated
            && (status.Error ?? ApiErrorCode.InvalidCredentials) == ApiErrorCode.InvalidCredentials
            && RecordFailure(username))
        {
            return Failure(ApiErrorCode.ApproachingLockout);
        }

        return status;
    }

    /// <inheritdoc />
    public Task<PasswordPolicy?> GetEffectivePasswordPolicyAsync() =>
        StatusInner.GetEffectivePasswordPolicyAsync();

    // ─── Private helpers ──────────────────────────────────────────────────────

    private IPasswordStatusReader StatusInner => _statusInner
        ?? throw new InvalidOperationException(
            "LockoutPasswordChangeProvider was built without a status reader; pass statusInner to wire the Status Check path.");

    private static PasswordStatus Failure(ApiErrorCode code) =>
        new(Authenticated: false, Error: code, ExpiresUtc: null, NeverExpires: false,
            Source: ExpirySource.Unknown, Policy: null);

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
                username, entry.Count, threshold);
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
            username, newCount, threshold);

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

        var (newCount, _) = _counters.AddOrUpdate(
            key,
            addValueFactory:    _ => (1, now + window),
            updateValueFactory: (_, existing) =>
                now >= existing.Expiry
                    ? (1, now + window)                              // window expired — start fresh
                    : (existing.Count + 1, existing.Expiry));        // keep original expiry (absolute window)

        return newCount;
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

    private void EvictExpiredEntries()
    {
        var now = _time.GetUtcNow();
        var evicted = 0;

        _logger.LogDebug("lockout-eviction: sweep-start active={Active}", _counters.Count);

        // Phase 1: Remove expired entries
        foreach (var kvp in _counters)
        {
            if (now >= kvp.Value.Expiry && _counters.TryRemove(kvp.Key, out _))
                evicted++;
        }

        // Phase 2: Safety cap — evict oldest 25% if dictionary is over-large
        const int MaxEntries = 10_000;
        if (_counters.Count > MaxEntries)
        {
            _logger.LogWarning(
                "Lockout dictionary has {Count} entries (cap={Cap}) — evicting oldest 25%",
                _counters.Count, MaxEntries);

            var toEvict = _counters
                .OrderBy(kvp => kvp.Value.Expiry)
                .Take(_counters.Count / 4)
                .Select(kvp => kvp.Key)
                .ToList();

            foreach (var key in toEvict)
                _counters.TryRemove(key, out _);

            evicted += toEvict.Count;
        }

        if (evicted > 0)
            _logger.LogDebug("Evicted {Count} lockout entries", evicted);
    }
}
