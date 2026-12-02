namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The account state that the account rules of Change Eligibility need. A directory adapter
/// supplies these facts after it has verified the current password; it makes no decision on them.
/// The group names can come from a reader that runs only when a group rule needs them.
/// </summary>
public sealed class AccountFacts
{
    private readonly Lazy<IReadOnlyCollection<string>?> _groupNames;

    private AccountFacts(string username, Func<IReadOnlyCollection<string>?> readGroupNames)
    {
        Username = username;
        _groupNames = new Lazy<IReadOnlyCollection<string>?>(readGroupNames, LazyThreadSafetyMode.None);
    }

    /// <summary>The username as the caller entered it. Used for logging only.</summary>
    public string Username { get; }

    /// <summary>
    /// The names of the groups the user is a member of, or <c>null</c> when the group lookup failed.
    /// An empty collection means the lookup succeeded and the user is in no group.
    /// Reading this property runs the adapter's group reader, at most once.
    /// </summary>
    public IReadOnlyCollection<string>? GroupNames => _groupNames.Value;

    /// <summary>The user's groups are already known.</summary>
    public static AccountFacts WithGroups(string username, IEnumerable<string> groupNames)
    {
        var names = groupNames.ToArray();
        return new AccountFacts(username, () => names);
    }

    /// <summary>The adapter could not read the user's groups.</summary>
    public static AccountFacts GroupLookupFailed(string username) => new(username, () => null);

    /// <summary>
    /// The adapter reads the user's groups only if a group rule needs them.
    /// <paramref name="readGroupNames"/> returns <c>null</c> when the lookup fails.
    /// </summary>
    public static AccountFacts ReadGroupsOnDemand(string username, Func<IEnumerable<string>?> readGroupNames) =>
        new(username, () => readGroupNames()?.ToArray());
}
