using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The one implementation of the group allow/deny rules for every Provider Mode.
/// </summary>
public sealed class AccountEligibility : IAccountEligibility
{
    private readonly IOptions<PasswordChangeOptions> _options;
    private readonly ILogger<AccountEligibility> _log;

    /// <summary>Creates the evaluator.</summary>
    /// <param name="options">Supplies the group lists and <see cref="PasswordChangeOptions.AllowOnGroupCheckFailure"/>.</param>
    /// <param name="log">Logger. Rejections log the username and the reason.</param>
    public AccountEligibility(IOptions<PasswordChangeOptions> options, ILogger<AccountEligibility> log)
    {
        _options = options;
        _log = log;
    }

    private bool HasGroupRule =>
        _options.Value.RestrictedAdGroups is { Count: > 0 } || _options.Value.AllowedAdGroups is { Count: > 0 };

    /// <inheritdoc />
    public ApiErrorItem? Evaluate(AccountFacts facts)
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

    private static ApiErrorItem NotPermitted() =>
        new(ApiErrorCode.ChangeNotPermitted, "Password change is not permitted for this account.");
}
