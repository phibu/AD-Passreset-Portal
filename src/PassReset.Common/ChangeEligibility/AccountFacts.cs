namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The account state that the account rules of Change Eligibility need. A directory adapter
/// reads these facts after it has verified the current password; it makes no decision on them.
/// </summary>
public sealed record AccountFacts
{
    private AccountFacts(string username, IReadOnlyCollection<string>? groupNames)
    {
        Username = username;
        GroupNames = groupNames;
    }

    /// <summary>The username as the caller entered it. Used for logging only.</summary>
    public string Username { get; }

    /// <summary>
    /// The names of the groups the user is a member of, or <c>null</c> when the group lookup failed.
    /// An empty collection means the lookup succeeded and the user is in no group.
    /// </summary>
    public IReadOnlyCollection<string>? GroupNames { get; }

    /// <summary>The adapter read the user's groups.</summary>
    public static AccountFacts WithGroups(string username, IEnumerable<string> groupNames) =>
        new(username, groupNames.ToArray());

    /// <summary>The adapter could not read the user's groups.</summary>
    public static AccountFacts GroupLookupFailed(string username) => new(username, null);
}
