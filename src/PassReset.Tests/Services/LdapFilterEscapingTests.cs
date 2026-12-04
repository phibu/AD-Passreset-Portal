using PassReset.PasswordProvider.Ldap;
using Xunit;

namespace PassReset.Tests.Services;

/// <summary>
/// LDAP filter injection guard (CodeQL cs/ldap-injection): every user-supplied value in a search
/// filter goes through <see cref="LdapPasswordChangeProvider.EscapeLdapFilterValue"/>. Expected
/// values follow RFC 4515 section 3: <c>\</c>, <c>*</c>, <c>(</c>, <c>)</c> and NUL become
/// <c>\5c</c>, <c>\2a</c>, <c>\28</c>, <c>\29</c> and <c>\00</c>.
/// </summary>
public class LdapFilterEscapingTests
{
    [Theory]
    [InlineData("alice", "alice")]
    [InlineData("alice@corp.example.com", "alice@corp.example.com")]
    [InlineData("Jörg Müller", "Jörg Müller")]
    [InlineData("", "")]
    public void OrdinaryValues_Unchanged(string input, string expected) =>
        Assert.Equal(expected, LdapPasswordChangeProvider.EscapeLdapFilterValue(input));

    [Theory]
    [InlineData(@"\", @"\5c")]
    [InlineData("*", @"\2a")]
    [InlineData("(", @"\28")]
    [InlineData(")", @"\29")]
    [InlineData("\0", @"\00")]
    public void EachSpecialCharacter_Escaped(string input, string expected) =>
        Assert.Equal(expected, LdapPasswordChangeProvider.EscapeLdapFilterValue(input));

    [Theory]
    // The backslash is escaped first, so the escape sequences added for the other
    // characters are not escaped a second time.
    [InlineData(@"\*", @"\5c\2a")]
    [InlineData(@"\2a", @"\5c2a")]
    [InlineData(@"DOMAIN\alice", @"DOMAIN\5calice")]
    public void Backslash_EscapedOnce(string input, string expected) =>
        Assert.Equal(expected, LdapPasswordChangeProvider.EscapeLdapFilterValue(input));

    [Fact]
    public void InjectionAttempt_CannotChangeTheFilter()
    {
        // Without escaping, "(sAMAccountName=*)(objectClass=*)" would match every object.
        var filter = $"(sAMAccountName={LdapPasswordChangeProvider.EscapeLdapFilterValue("*)(objectClass=*")})";

        Assert.Equal(@"(sAMAccountName=\2a\29\28objectClass=\2a)", filter);
    }
}
