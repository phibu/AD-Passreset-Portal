using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using Xunit;

namespace PassReset.Tests.ChangeEligibility;

public sealed class AccountEligibilityTests
{
    private static AccountEligibility BuildSut(
        List<string>? allowed = null,
        List<string>? restricted = null,
        bool allowOnGroupCheckFailure = false) =>
        new(Options.Create(new PasswordChangeOptions
            {
                AllowedAdGroups = allowed,
                RestrictedAdGroups = restricted,
                AllowOnGroupCheckFailure = allowOnGroupCheckFailure,
            }),
            NullLogger<AccountEligibility>.Instance);

    [Fact]
    public void UserInAnAllowedGroup_IsEligible()
    {
        var sut = BuildSut(allowed: new() { "Helpdesk" });

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", new[] { "Sales", "Helpdesk" }));

        Assert.Null(result);
    }

    [Fact]
    public void UserInARestrictedGroup_IsNotPermitted()
    {
        var sut = BuildSut(restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", new[] { "domain admins" }));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public void UserInNoAllowedGroup_IsNotPermitted()
    {
        var sut = BuildSut(allowed: new() { "Helpdesk" });

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", new[] { "Sales" }));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public void UserInBothAnAllowedAndARestrictedGroup_IsNotPermitted()
    {
        var sut = BuildSut(allowed: new() { "Helpdesk" }, restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", new[] { "Helpdesk", "Domain Admins" }));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public void GroupLookupFailed_OptionOff_IsNotPermitted()
    {
        // Deny-list only: an empty group list would look "unrestricted", so a failed lookup must fail closed.
        var sut = BuildSut(restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.GroupLookupFailed("alice"));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public void GroupLookupFailed_OptionOn_IsEligible()
    {
        var sut = BuildSut(restricted: new() { "Domain Admins" }, allowOnGroupCheckFailure: true);

        var result = sut.Evaluate(AccountFacts.GroupLookupFailed("alice"));

        Assert.Null(result);
    }

    [Fact]
    public void NoGroupRuleConfigured_DoesNotReadTheGroups_AndBlocksNothing()
    {
        var sut = BuildSut(allowed: new(), restricted: null);
        var reads = 0;

        var result = sut.Evaluate(AccountFacts.ReadGroupsOnDemand("alice", () => { reads++; return null; }));

        Assert.Null(result);
        Assert.Equal(0, reads);
    }

    [Fact]
    public void AGroupRuleConfigured_ReadsTheGroupsOnDemand()
    {
        var sut = BuildSut(restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.ReadGroupsOnDemand("alice", () => new[] { "Domain Admins" }));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }

    [Fact]
    public void OnDemandReadFails_IsTreatedAsAFailedLookup()
    {
        var sut = BuildSut(restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.ReadGroupsOnDemand("alice", () => null));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }
}
