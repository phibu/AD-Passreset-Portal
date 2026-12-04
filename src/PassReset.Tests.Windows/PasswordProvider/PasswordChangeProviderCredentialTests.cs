using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using PassReset.PasswordProvider;
using PassReset.Tests.Windows.Fakes;

namespace PassReset.Tests.Windows.PasswordProvider;

/// <summary>
/// ADR-0004: a correct password that has expired or must change at next logon passes the
/// credential check, so these users can still change it. The directory's own check rejects
/// such a password; the Windows adapter then accepts it from the network logon's Win32 error.
/// </summary>
public sealed class PasswordChangeProviderCredentialTests
{
    private const string Password = "CorrectPass1!";
    private const string NewPassword = "NewPass1!";

    private readonly FakePasswordChangeDirectory _directory = new();
    private readonly FakeAccount _alice;

    public PasswordChangeProviderCredentialTests() =>
        _alice = _directory.AddAccount("alice", "alice@corp.example.com", Password);

    [Theory]
    [InlineData(FakeAccount.ErrorPasswordExpired)]
    [InlineData(FakeAccount.ErrorPasswordMustChange)]
    public async Task CorrectPassword_ExpiredOrMustChange_ChangesThePassword(int logonError)
    {
        _alice.CorrectPasswordLogonError = logonError;

        var result = await Build().PerformPasswordChangeAsync("alice", Password, NewPassword);

        Assert.Null(result);
        Assert.True(_alice.HasPassword(NewPassword));
    }

    [Theory]
    [InlineData(FakeAccount.ErrorPasswordExpired)]
    [InlineData(FakeAccount.ErrorPasswordMustChange)]
    public async Task WrongPassword_ExpiredOrMustChange_ReturnsInvalidCredentials(int logonError)
    {
        _alice.CorrectPasswordLogonError = logonError;

        var result = await Build().PerformPasswordChangeAsync("alice", "WrongPass1!", NewPassword);

        Assert.Equal(ApiErrorCode.InvalidCredentials, result?.ErrorCode);
        Assert.Equal(0, _alice.SavedChanges);
    }

    [Fact]
    public async Task MustChangeFlagSet_ClearsTheFlagAfterTheChange()
    {
        _alice.LastPasswordSet = null;
        _alice.CorrectPasswordLogonError = FakeAccount.ErrorPasswordMustChange;

        var result = await Build().PerformPasswordChangeAsync("alice", Password, NewPassword);

        Assert.Null(result);
        Assert.True(_alice.MustChangeFlagCleared);
    }

    private PasswordChangeProvider Build()
    {
        var opts = Options.Create(new PasswordChangeOptions
        {
            AllowedUsernameAttributes = new[] { "samaccountname" },
        });
        return new PasswordChangeProvider(
            NullLogger<PasswordChangeProvider>.Instance,
            opts,
            Substitute.For<IPrincipalContextFactory>(),
            _directory,
            new AccountEligibility(opts, NullLogger<AccountEligibility>.Instance));
    }
}
