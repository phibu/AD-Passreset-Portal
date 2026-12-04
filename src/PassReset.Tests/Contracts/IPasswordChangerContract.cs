using PassReset.Common;
using PassReset.Common.LocalPolicy;
using Xunit;

namespace PassReset.Tests.Contracts;

/// <summary>
/// Shared behavioral contract every <see cref="IPasswordChanger"/> implementation
/// must satisfy. Enforces parity between the Windows-native provider and the
/// cross-platform LDAP provider. Subclasses supply a <see cref="CreateProvider"/> +
/// <see cref="SeedUser"/> fixture that is constructed fresh for each test.
/// </summary>
/// <remarks>
/// Fixtures: <c>LdapPasswordChangeProviderContractTests</c> (LDAP adapter over <c>FakeLdapSession</c>)
/// and, in <c>PassReset.Tests.Windows</c>, <c>PasswordChangeProviderContractTests</c> (Windows
/// adapter over <c>FakePasswordChangeDirectory</c>).
/// Additional scenarios intentionally NOT enforced here — they are covered elsewhere:
///   AllowedGroup miss -> ChangeNotPermitted       (see AccountEligibilityTests: the rules are provider-neutral)
///   Group read failure -> AllowOnGroupCheckFailure (per adapter: LDAP and Windows adapter tests)
///   Disabled account -> ChangeNotPermitted        (provider-specific)
///   Portal lockout   -> PortalLockout             (LockoutPasswordChangeProvider decorator)
/// </remarks>
public abstract class IPasswordChangerContract
{
    /// <summary>
    /// Build a fresh provider instance (plus any test-fake dependencies) for a single test.
    /// Must be idempotent and isolated across calls — no shared state between tests.
    /// </summary>
    protected abstract IPasswordChanger CreateProvider();

    /// <summary>
    /// Seed a user into the provider's backing fake so that a lookup for
    /// <paramref name="username"/> finds a DN and a Modify call with
    /// <paramref name="currentPassword"/> succeeds (while any other current-password
    /// value surfaces <see cref="ApiErrorCode.InvalidCredentials"/>).
    /// </summary>
    protected abstract TestUser SeedUser(string username, string currentPassword);

    /// <summary>
    /// Like <see cref="SeedUser"/>, and also makes the user a member of <paramref name="groups"/>.
    /// </summary>
    protected abstract TestUser SeedUserInGroups(string username, string currentPassword, params string[] groups);

    /// <summary>
    /// Builds a fresh provider configured with <paramref name="group"/> in <c>RestrictedAdGroups</c>.
    /// </summary>
    protected abstract IPasswordChanger CreateProviderRestricting(string group);

    /// <summary>
    /// Builds a fresh provider with <c>EnforceMinimumPasswordAge</c> on and a domain minimum
    /// password age of one day.
    /// </summary>
    protected abstract IPasswordChanger CreateProviderEnforcingMinimumAge();

    /// <summary>
    /// Like <see cref="SeedUser"/>, and the user last changed the password one hour ago.
    /// </summary>
    protected abstract TestUser SeedUserChangedRecently(string username, string currentPassword);

    /// <summary>
    /// Reconstructs <see cref="Sut"/> so that <paramref name="term"/> is in the
    /// banned-words list used by the outermost LocalPolicy decorator. Implementations
    /// write a banned-words file and rebuild the DI chain.
    /// </summary>
    protected abstract IPasswordChanger SeedBannedWord(string term);

    protected sealed record TestUser(string Username, string Password);

    [Fact]
    public virtual async Task InvalidCredentials_ReturnsInvalidCredentials()
    {
        var provider = CreateProvider();
        var user = SeedUser("alice", "CorrectPass1!");

        var result = await provider.PerformPasswordChangeAsync(user.Username, "WrongPass1!", "NewPass1!");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.InvalidCredentials, result!.ErrorCode);
    }

    [Fact]
    public virtual async Task UnknownUser_ReturnsUserNotFound()
    {
        var provider = CreateProvider();
        // No SeedUser call — no user exists under any AllowedUsernameAttributes filter.

        var result = await provider.PerformPasswordChangeAsync("ghost", "any", "NewPass1!");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.UserNotFound, result!.ErrorCode);
    }

    [Fact]
    public virtual async Task HappyPath_ReturnsNull()
    {
        var provider = CreateProvider();
        var user = SeedUser("alice", "CorrectPass1!");

        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, "NewPass1!");

        Assert.Null(result);
    }

    [Fact]
    public virtual async Task WeakPassword_ReturnsComplexPassword()
    {
        var provider = CreateProvider();
        var user = SeedUser("alice", "CorrectPass1!");

        // Contract convention: the sentinel value "weak" signals the fixture to emit
        // the directory's complexity-violation response (AD: ConstraintViolation with
        // ERROR_PASSWORD_RESTRICTION 0x52D; Windows: equivalent COMException mapping).
        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, "weak");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.ComplexPassword, result!.ErrorCode);
    }

    [Fact]
    public virtual async Task UsernameFallback_MatchesUpnAfterSamMiss()
    {
        var provider = CreateProvider();
        // Username is the UPN form — fixture seeds against UPN, not sAMAccountName,
        // so the provider must fall through past the sAM search to find the user.
        var user = SeedUser("dave@corp.example.com", "CorrectPass1!");

        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, "NewPass1!");

        Assert.Null(result);
    }

    [Fact]
    public virtual async Task EmptyNewPassword_ReturnsComplexPassword()
    {
        var provider = CreateProvider();
        var user = SeedUser("alice", "CorrectPass1!");

        // Empty/too-short new password is a complexity violation from the directory's perspective.
        // Fixture routes this through the same "weak" sentinel path.
        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, string.Empty);

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.ComplexPassword, result!.ErrorCode);
    }

    [Fact]
    public virtual async Task IdenticalOldAndNew_ReturnsComplexPassword()
    {
        var provider = CreateProvider();
        var user = SeedUser("alice", "CorrectPass1!");

        // Old == new is an AD password-history violation → ComplexPassword semantics.
        // Fixture treats this as another "weak" sentinel case.
        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, user.Password);

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.ComplexPassword, result!.ErrorCode);
    }

    [Fact]
    public virtual async Task LocalBannedWord_ReturnsBannedWord()
    {
        var user = SeedUser("alice", "CorrectPass1!");
        var provider = SeedBannedWord("acme");

        var result = await provider.PerformPasswordChangeAsync(
            user.Username, user.Password, "ACMErocks42!");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.BannedWord, result!.ErrorCode);
    }

    // ADR-0004: the account rules (Change Eligibility) run only after the current password is verified.

    [Fact]
    public virtual async Task WrongPassword_InRestrictedGroup_ReturnsInvalidCredentials()
    {
        var provider = CreateProviderRestricting("Domain Admins");
        var user = SeedUserInGroups("alice", "CorrectPass1!", "Domain Admins");

        var result = await provider.PerformPasswordChangeAsync(user.Username, "WrongPass1!", "NewPass1!");

        Assert.Equal(ApiErrorCode.InvalidCredentials, result?.ErrorCode);
    }

    [Fact]
    public virtual async Task CorrectPassword_InRestrictedGroup_ReturnsChangeNotPermitted()
    {
        var provider = CreateProviderRestricting("Domain Admins");
        var user = SeedUserInGroups("alice", "CorrectPass1!", "Domain Admins");

        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, "NewPass1!");

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public virtual async Task WrongPassword_ChangedTooRecently_ReturnsInvalidCredentials()
    {
        var provider = CreateProviderEnforcingMinimumAge();
        var user = SeedUserChangedRecently("alice", "CorrectPass1!");

        var result = await provider.PerformPasswordChangeAsync(user.Username, "WrongPass1!", "NewPass1!");

        Assert.Equal(ApiErrorCode.InvalidCredentials, result?.ErrorCode);
    }

    [Fact]
    public virtual async Task CorrectPassword_ChangedTooRecently_ReturnsPasswordTooRecentlyChanged()
    {
        var provider = CreateProviderEnforcingMinimumAge();
        var user = SeedUserChangedRecently("alice", "CorrectPass1!");

        var result = await provider.PerformPasswordChangeAsync(user.Username, user.Password, "NewPass1!");

        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, result?.ErrorCode);
    }
}
