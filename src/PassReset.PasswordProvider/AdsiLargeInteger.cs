using System.Reflection;

namespace PassReset.PasswordProvider;

/// <summary>
/// Reads an AD LargeInteger attribute (for example <c>minPwdAge</c>, <c>maxPwdAge</c>) from a
/// <c>DirectoryEntry.Properties[...].Value</c>. ADSI returns these values as a COM
/// <c>IADsLargeInteger</c> (<c>System.__ComObject</c>), not as a <see cref="long"/> (issue #140).
/// </summary>
internal static class AdsiLargeInteger
{
    /// <summary>
    /// Returns the 64-bit value, or <see langword="null"/> when <paramref name="value"/> is
    /// missing or has no <c>HighPart</c>/<c>LowPart</c>.
    /// </summary>
    public static long? ToInt64(object? value)
    {
        if (value is null)
            return null;
        if (value is long longValue)
            return longValue;

        // InvokeMember goes through IDispatch for a COM object and through reflection for a
        // managed object, so no COM interop reference to ActiveDs is necessary.
        try
        {
            var high = (int)ReadProperty(value, "HighPart");
            var low  = (int)ReadProperty(value, "LowPart");
            return ((long)high << 32) | (uint)low;
        }
        catch (MissingMethodException ex)
        {
            // Throw, do not fall back: a silent fallback hid issue #140.
            throw new InvalidCastException(
                $"Expected a long or an IADsLargeInteger, got {value.GetType().FullName}.", ex);
        }
    }

    /// <summary>
    /// Reads an AD interval attribute (a negative count of 100-ns ticks) as a positive
    /// <see cref="TimeSpan"/>. Returns <see cref="TimeSpan.MaxValue"/> for the AD "never" value
    /// (<see cref="long.MinValue"/>) and <see langword="null"/> when the value is missing.
    /// </summary>
    public static TimeSpan? ToInterval(object? value) =>
        ToInt64(value) switch
        {
            null => null,
            long.MinValue => TimeSpan.MaxValue,
            var ticks => TimeSpan.FromTicks(Math.Abs(ticks.Value)),
        };

    private static object ReadProperty(object target, string name) =>
        target.GetType().InvokeMember(name, BindingFlags.GetProperty, binder: null, target, args: null)!;
}
