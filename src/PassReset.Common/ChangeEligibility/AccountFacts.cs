namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// The account state that the account rules of Change Eligibility need. A directory adapter
/// supplies these facts after it has verified the current password; it makes no decision on them.
/// Each fact can come from a reader that runs only when a rule needs it, at most once.
/// </summary>
public sealed class AccountFacts
{
    private readonly Lazy<IReadOnlyCollection<string>?> _groupNames;
    private readonly Lazy<DateTimeOffset?> _passwordLastSet;
    private readonly Lazy<TimeSpan> _minimumPasswordAge;

    private AccountFacts(
        string username,
        Lazy<IReadOnlyCollection<string>?> groupNames,
        Lazy<DateTimeOffset?> passwordLastSet,
        Lazy<TimeSpan> minimumPasswordAge)
    {
        Username = username;
        _groupNames = groupNames;
        _passwordLastSet = passwordLastSet;
        _minimumPasswordAge = minimumPasswordAge;
    }

    private AccountFacts(string username, Func<IReadOnlyCollection<string>?> readGroupNames)
        : this(username,
            new Lazy<IReadOnlyCollection<string>?>(readGroupNames, LazyThreadSafetyMode.None),
            new Lazy<DateTimeOffset?>((DateTimeOffset?)null),
            new Lazy<TimeSpan>(TimeSpan.Zero))
    {
    }

    /// <summary>The username as the caller entered it. Used for logging only.</summary>
    public string Username { get; }

    /// <summary>
    /// The names of the groups the user is a member of, or <c>null</c> when the group lookup failed.
    /// An empty collection means the lookup succeeded and the user is in no group.
    /// Reading this property runs the adapter's group reader, at most once.
    /// </summary>
    public IReadOnlyCollection<string>? GroupNames => _groupNames.Value;

    /// <summary>
    /// When the user last set the password (<c>pwdLastSet</c>), or <c>null</c> when it is not set:
    /// the must-change-at-next-logon flag is on, or the adapter could not read the value. The
    /// minimum-age rule does not apply then; the directory stays the final authority.
    /// Reading this property runs the adapter's reader, at most once.
    /// </summary>
    public DateTimeOffset? PasswordLastSet => _passwordLastSet.Value;

    /// <summary>
    /// The effective minimum password age of the domain (<c>minPwdAge</c>).
    /// <see cref="TimeSpan.Zero"/> means no minimum age, or that the adapter could not read it.
    /// Reading this property runs the adapter's reader, at most once.
    /// </summary>
    public TimeSpan MinimumPasswordAge => _minimumPasswordAge.Value;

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

    /// <summary>Returns these facts with the password age already known.</summary>
    /// <param name="passwordLastSet">See <see cref="PasswordLastSet"/>.</param>
    /// <param name="minimumPasswordAge">See <see cref="MinimumPasswordAge"/>.</param>
    public AccountFacts WithPasswordAge(DateTimeOffset? passwordLastSet, TimeSpan minimumPasswordAge) =>
        ReadPasswordAgeOnDemand(() => passwordLastSet, () => minimumPasswordAge);

    /// <summary>
    /// Returns these facts with the password age read only if the minimum-age rule needs it.
    /// Each reader runs at most once. A reader returns the "unknown" value of
    /// <see cref="PasswordLastSet"/> or <see cref="MinimumPasswordAge"/> when its read fails.
    /// </summary>
    public AccountFacts ReadPasswordAgeOnDemand(
        Func<DateTimeOffset?> readPasswordLastSet,
        Func<TimeSpan> readMinimumPasswordAge) =>
        new(Username,
            _groupNames,
            new Lazy<DateTimeOffset?>(readPasswordLastSet, LazyThreadSafetyMode.None),
            new Lazy<TimeSpan>(readMinimumPasswordAge, LazyThreadSafetyMode.None));
}
