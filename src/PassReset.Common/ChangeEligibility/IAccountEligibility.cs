namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The account rules of Change Eligibility: group allow/deny,
/// <see cref="PasswordChangeOptions.AllowOnGroupCheckFailure"/>, and the minimum password age
/// (<see cref="PasswordChangeOptions.EnforceMinimumPasswordAge"/>). Provider-neutral and pure.
/// A directory adapter calls it after it has verified the current password and before the
/// directory write, so a caller with a wrong password never gets an account-rule result (ADR-0004).
/// </summary>
public interface IAccountEligibility
{
    /// <summary>
    /// Returns <see cref="ApiErrorCode.ChangeNotPermitted"/> when a group rule blocks the change,
    /// <see cref="ApiErrorCode.PasswordTooRecentlyChanged"/> when the minimum password age has not
    /// elapsed, otherwise <c>null</c>. Reads <see cref="AccountFacts.GroupNames"/> only when a group
    /// rule is configured, and the password age only when the minimum-age rule is on.
    /// </summary>
    ApiErrorItem? Evaluate(AccountFacts facts);
}
