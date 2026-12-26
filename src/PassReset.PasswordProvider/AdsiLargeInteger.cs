using System.DirectoryServices;
using System.Reflection;
using System.Runtime.InteropServices;

namespace PassReset.PasswordProvider;

/// <summary>
/// Reads AD LargeInteger attributes (for example <c>minPwdAge</c>, <c>maxPwdAge</c>) from a
/// <see cref="DirectoryEntry"/>. ADSI returns these values as a COM <c>IADsLargeInteger</c>
/// (<c>System.__ComObject</c>), not as a <see cref="long"/> (issue #140).
/// </summary>
internal static class AdsiLargeInteger
{
    private const int DISP_E_UNKNOWNNAME = unchecked((int)0x80020006);

    /// <summary>Reads an AD interval attribute of <paramref name="entry"/>. See <see cref="ToInterval"/>.</summary>
    /// <param name="entry">The directory object, for example the domain root.</param>
    /// <param name="attribute">The attribute name, for example <c>maxPwdAge</c>.</param>
    /// <returns>The interval, or <see langword="null"/> when the attribute has no value.</returns>
    /// <exception cref="InvalidCastException">The value is not a LargeInteger.</exception>
    public static TimeSpan? ReadInterval(DirectoryEntry entry, string attribute) =>
        ToInterval(entry.Properties[attribute].Value);

    /// <summary>
    /// Converts an AD interval value (a negative count of 100-ns ticks) to a positive
    /// <see cref="TimeSpan"/>.
    /// </summary>
    /// <param name="value">A <see cref="long"/>, an <c>IADsLargeInteger</c>, or <see langword="null"/>.</param>
    /// <returns>
    /// The interval; <see cref="TimeSpan.MaxValue"/> for the AD "never" value
    /// (<see cref="long.MinValue"/>); <see langword="null"/> when <paramref name="value"/> is missing.
    /// </returns>
    /// <exception cref="InvalidCastException"><paramref name="value"/> is not a LargeInteger.</exception>
    public static TimeSpan? ToInterval(object? value) =>
        ToInt64(value) switch
        {
            null => null,
            long.MinValue => TimeSpan.MaxValue,
            var ticks => TimeSpan.FromTicks(Math.Abs(ticks.Value)),
        };

    /// <summary>Converts a LargeInteger attribute value to its 64-bit value.</summary>
    /// <param name="value">A <see cref="long"/>, an <c>IADsLargeInteger</c>, or <see langword="null"/>.</param>
    /// <returns>The 64-bit value, or <see langword="null"/> when <paramref name="value"/> is missing.</returns>
    /// <exception cref="InvalidCastException">
    /// <paramref name="value"/> has no <c>HighPart</c>/<c>LowPart</c>. This throws and does not
    /// fall back, because a silent fallback hid issue #140.
    /// </exception>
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
        catch (Exception ex) when (ex is MissingMethodException
                                   || ex is COMException { HResult: DISP_E_UNKNOWNNAME })
        {
            throw new InvalidCastException(
                $"Expected a long or an IADsLargeInteger, got {value.GetType().FullName}.", ex);
        }
    }

    private static object ReadProperty(object target, string name) =>
        target.GetType().InvokeMember(name, BindingFlags.GetProperty, binder: null, target, args: null)!;
}
