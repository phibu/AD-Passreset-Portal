namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The account rules of Change Eligibility: group allow/deny and
/// <see cref="PasswordChangeOptions.AllowOnGroupCheckFailure"/>. Provider-neutral and pure.
/// A directory adapter calls it after it has verified the current password and before the
/// directory write, so a caller with a wrong password never gets an account-rule result (ADR-0004).
/// </summary>
public interface IAccountEligibility
{
    /// <summary>
    /// True when a group rule is configured. When false, the adapter can skip the group lookup.
    /// </summary>
    bool NeedsGroupMembership { get; }

    /// <summary>
    /// Returns <see cref="ApiErrorCode.ChangeNotPermitted"/> when the account rules block the change,
    /// otherwise <c>null</c>.
    /// </summary>
    ApiErrorItem? Evaluate(AccountFacts facts);
}
