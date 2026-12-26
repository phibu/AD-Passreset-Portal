namespace PassReset.PasswordProvider.Ldap;

/// <summary>
/// Converts AD interval attributes (<c>minPwdAge</c>, <c>maxPwdAge</c>) from their LDAP string value.
/// The mapping is the same as in the Windows provider, so both Provider Modes report the same policy.
/// </summary>
internal static class AdInterval
{
    /// <summary>
    /// Converts an AD interval value (a negative count of 100-ns ticks) to a positive <see cref="TimeSpan"/>.
    /// </summary>
    /// <param name="value">The attribute value, for example <c>-864000000000</c> (1 day).</param>
    /// <returns>
    /// The interval; <see cref="TimeSpan.MaxValue"/> for the AD "never" value
    /// (<see cref="long.MinValue"/>, on which <see cref="Math.Abs(long)"/> overflows);
    /// <see langword="null"/> when <paramref name="value"/> is missing or not a number.
    /// </returns>
    public static TimeSpan? Parse(string? value)
    {
        if (!long.TryParse(value, out var ticks))
            return null;

        return ticks == long.MinValue ? TimeSpan.MaxValue : TimeSpan.FromTicks(Math.Abs(ticks));
    }

    /// <summary>
    /// Converts an interval to the whole days of <see cref="PassReset.Common.PasswordPolicy"/>,
    /// which uses 0 for "no policy": a missing value and the AD "never" value.
    /// </summary>
    /// <param name="interval">A result of <see cref="Parse"/>.</param>
    /// <returns>The whole days, or 0.</returns>
    public static int ToPolicyDays(TimeSpan? interval) =>
        interval is { } value && value != TimeSpan.MaxValue ? (int)value.TotalDays : 0;
}
