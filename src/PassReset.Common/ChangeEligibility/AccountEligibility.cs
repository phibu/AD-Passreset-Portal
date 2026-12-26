using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The one implementation of the account rules for every Provider Mode: group allow/deny,
/// then the minimum password age.
/// </summary>
public sealed class AccountEligibility : IAccountEligibility
{
    private readonly IOptions<PasswordChangeOptions> _options;
    private readonly ILogger<AccountEligibility> _log;
    private readonly TimeProvider _time;

    /// <summary>Creates the evaluator.</summary>
    /// <param name="options">
    /// Supplies the group lists, <see cref="PasswordChangeOptions.AllowOnGroupCheckFailure"/> and
    /// <see cref="PasswordChangeOptions.EnforceMinimumPasswordAge"/>.
    /// </param>
    /// <param name="log">Logger. Rejections log the username and the reason.</param>
    /// <param name="timeProvider">Clock for the minimum-age rule. Defaults to <see cref="TimeProvider.System"/>.</param>
    public AccountEligibility(
        IOptions<PasswordChangeOptions> options,
        ILogger<AccountEligibility> log,
        TimeProvider? timeProvider = null)
    {
        _options = options;
        _log = log;
        _time = timeProvider ?? TimeProvider.System;
    }

    private bool HasGroupRule =>
        _options.Value.RestrictedAdGroups is { Count: > 0 } || _options.Value.AllowedAdGroups is { Count: > 0 };

    /// <inheritdoc />
    public ApiErrorItem? Evaluate(AccountFacts facts) =>
        EvaluateGroups(facts) ?? EvaluateMinimumPasswordAge(facts);

    private ApiErrorItem? EvaluateGroups(AccountFacts facts)
    {
        // No group rule: never read the groups (saves the directory round-trip).
        if (!HasGroupRule)
            return null;

        if (facts.GroupNames is null)
        {
            // The adapter already logged the lookup fault as an error; this logs the decision.
            var allow = _options.Value.AllowOnGroupCheckFailure;
            _log.LogWarning(
                "Group lookup failed for {Username}; cannot evaluate group policy — {Action} per AllowOnGroupCheckFailure={Flag}",
                facts.Username, allow ? "allowing" : "denying", allow);
            return allow ? null : NotPermitted();
        }

        var restricted = _options.Value.RestrictedAdGroups ?? new List<string>();
        var groups = new HashSet<string>(facts.GroupNames, StringComparer.OrdinalIgnoreCase);

        var hit = restricted.FirstOrDefault(groups.Contains);
        if (hit is not null)
        {
            _log.LogWarning("Change denied: user {Username} is in restricted group {Group}", facts.Username, hit);
            return NotPermitted();
        }

        var allowed = _options.Value.AllowedAdGroups ?? new List<string>();
        if (allowed.Count > 0 && !allowed.Any(groups.Contains))
        {
            _log.LogWarning("Change denied: user {Username} is not in any of the AllowedAdGroups", facts.Username);
            return NotPermitted();
        }

        return null;
    }

    private ApiErrorItem? EvaluateMinimumPasswordAge(AccountFacts facts)
    {
        // Rule off: never read the age facts (saves the directory round-trips).
        if (!_options.Value.EnforceMinimumPasswordAge)
            return null;

        var minAge = facts.MinimumPasswordAge;
        if (minAge <= TimeSpan.Zero)
            return null;

        // No pwdLastSet: the must-change flag is set, so the user must be able to change now.
        if (facts.PasswordLastSet is not { } lastSet)
            return null;

        // A DC clock ahead of ours gives a negative value; with a "never" minimum age (TimeSpan.MaxValue)
        // the subtraction below would then overflow.
        var elapsed = _time.GetUtcNow() - lastSet;
        if (elapsed < TimeSpan.Zero)
            elapsed = TimeSpan.Zero;
        if (elapsed >= minAge)
            return null;

        var remaining = minAge - elapsed;
        var remainingMinutes = Math.Max(1, (int)Math.Ceiling(remaining.TotalMinutes));
        var policyMinutes = Math.Max(1, (int)Math.Ceiling(minAge.TotalMinutes));
        var elapsedMinutes = Math.Max(0, (int)Math.Floor(elapsed.TotalMinutes));

        _log.LogWarning(
            "Change denied: user {Username} changed the password {Elapsed} ago; minimum password age is {MinAge}",
            facts.Username, elapsed, minAge);

        return new ApiErrorItem(ApiErrorCode.PasswordTooRecentlyChanged,
            $"Password was changed {elapsedMinutes} minute(s) ago; " +
            $"AD policy requires {policyMinutes} minute(s) between changes " +
            $"({remainingMinutes} minute(s) remaining).");
    }

    private static ApiErrorItem NotPermitted() =>
        new(ApiErrorCode.ChangeNotPermitted, "Password change is not permitted for this account.");
}
