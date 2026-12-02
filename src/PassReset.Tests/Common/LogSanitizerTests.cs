using PassReset.Common;
using Xunit;

namespace PassReset.Tests.Common;

/// <summary>
/// Log-forging guard (CodeQL cs/log-forging): a user-supplied value must not be able to
/// start a new line or inject other control characters into a plain-text log sink.
/// </summary>
public class LogSanitizerTests
{
    [Theory]
    [InlineData("alice", "alice")]
    [InlineData("alice@example.com", "alice@example.com")]
    [InlineData("DOMAIN\\alice", "DOMAIN\\alice")]
    [InlineData("Jörg Müller", "Jörg Müller")]
    [InlineData("", "")]
    public void NormalValues_Unchanged(string input, string expected) =>
        Assert.Equal(expected, LogSanitizer.ForLog(input));

    [Theory]
    [InlineData("alice\r\nINFO forged entry", "alice\\r\\nINFO forged entry")]
    [InlineData("alice\nforged", "alice\\nforged")]
    [InlineData("alice\rforged", "alice\\rforged")]
    public void LineBreaks_Escaped(string input, string expected) =>
        Assert.Equal(expected, LogSanitizer.ForLog(input));

    // Character codes, not literals: the C# lexer treats U+2028/U+2029 in a literal as a line break.
    [Theory]
    [InlineData(0x0009)]   // TAB
    [InlineData(0x0000)]   // NUL
    [InlineData(0x001B)]   // ESC
    [InlineData(0x0085)]   // NEL, a Unicode line break
    [InlineData(0x2028)]   // LINE SEPARATOR
    [InlineData(0x2029)]   // PARAGRAPH SEPARATOR
    public void OtherControlAndLineSeparatorChars_Replaced(int code) =>
        Assert.Equal("al?ice", LogSanitizer.ForLog("al" + (char)code + "ice"));

    [Fact]
    public void Null_StaysNull() => Assert.Null(LogSanitizer.ForLog(null));
}
