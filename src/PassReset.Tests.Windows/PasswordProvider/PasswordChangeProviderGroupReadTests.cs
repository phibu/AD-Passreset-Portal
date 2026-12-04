using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using PassReset.PasswordProvider;
using PassReset.Tests.Windows.Fakes;

namespace PassReset.Tests.Windows.PasswordProvider;

/// <summary>
/// The Windows adapter reads groups with <c>GetGroups()</c> and falls back to
/// <c>GetAuthorizationGroups()</c>. When both fail, it leaves the decision to
/// <see cref="PasswordChangeOptions.AllowOnGroupCheckFailure"/>, the same as LDAP mode.
/// </summary>
public sealed class PasswordChangeProviderGroupReadTests
{
    private const string Password = "CorrectPass1!";
    private const string NewPassword = "NewPass1!";

    private readonly FakePasswordChangeDirectory _directory = new();
    private readonly FakeAccount _alice;

    public PasswordChangeProviderGroupReadTests()
    {
        _alice = _directory.AddAccount("alice", "alice@corp.example.com", Password);
        _alice.Groups.Add("Domain Admins");
    }

    [Fact]
    public async Task GetGroupsFails_FallsBackToAuthorizationGroups()
    {
        _alice.GetGroupsFails = true;
        var provider = Build(allowOnGroupCheckFailure: true);

        var result = await provider.PerformPasswordChangeAsync("alice", Password, NewPassword);

        // The fallback read found the restricted group, so the group-failure option never applied.
        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
        Assert.Equal(0, _alice.SavedChanges);
    }

    [Fact]
    public async Task BothGroupReadsFail_AllowOnGroupCheckFailure_ChangesThePassword()
    {
        FailBothGroupReads();
        var provider = Build(allowOnGroupCheckFailure: true);

        var result = await provider.PerformPasswordChangeAsync("alice", Password, NewPassword);

        Assert.Null(result);
        Assert.True(_alice.HasPassword(NewPassword));
    }

    [Fact]
    public async Task BothGroupReadsFail_WithoutAllowOnGroupCheckFailure_ReturnsChangeNotPermitted()
    {
        FailBothGroupReads();
        var provider = Build(allowOnGroupCheckFailure: false);

        var result = await provider.PerformPasswordChangeAsync("alice", Password, NewPassword);

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
        Assert.Equal(0, _alice.SavedChanges);
    }

    private void FailBothGroupReads()
    {
        _alice.GetGroupsFails = true;
        _alice.GetAuthorizationGroupsFails = true;
    }

    private PasswordChangeProvider Build(bool allowOnGroupCheckFailure)
    {
        var opts = new PasswordChangeOptions
        {
            AllowedUsernameAttributes = new[] { "samaccountname" },
            // A group rule makes the evaluator read the groups.
            RestrictedAdGroups = new() { "Domain Admins" },
            AllowOnGroupCheckFailure = allowOnGroupCheckFailure,
        };
        return new PasswordChangeProvider(
            NullLogger<PasswordChangeProvider>.Instance,
            Options.Create(opts),
            Substitute.For<IPrincipalContextFactory>(),
            _directory,
            new AccountEligibility(Options.Create(opts), NullLogger<AccountEligibility>.Instance));
    }
}
