using System.Globalization;

namespace PassReset.Common;

/// <summary>
/// Makes a user-supplied value safe to write into an app-log line (log forging,
/// CodeQL <c>cs/log-forging</c>): a value must not be able to start a new line or inject
/// control characters into a plain-text sink. Normal values pass through unchanged.
/// </summary>
public static class LogSanitizer
{
    /// <summary>
    /// Returns <paramref name="value"/> with CR and LF escaped as <c>\r</c> / <c>\n</c>, and every
    /// other control character or Unicode line/paragraph separator replaced by <c>?</c>.
    /// Returns null for null.
    /// </summary>
    public static string? ForLog(string? value)
    {
        // Return constants, never the raw input: CodeQL's taint tracking cannot see that
        // the value is null/empty here and would treat a `return value;` as an unsanitized path.
        if (value is null) return null;
        if (value.Length == 0) return string.Empty;

        var escaped = value
            .Replace("\r", "\\r", StringComparison.Ordinal)
            .Replace("\n", "\\n", StringComparison.Ordinal);

        return escaped.Any(IsUnsafe)
            ? string.Concat(escaped.Select(c => IsUnsafe(c) ? '?' : c))
            : escaped;
    }

    private static bool IsUnsafe(char c) =>
        char.IsControl(c) ||
        CharUnicodeInfo.GetUnicodeCategory(c) is UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator;
}
