using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using PassReset.Tests.Fakes;
using Xunit;

namespace PassReset.Tests.ChangeEligibility;

public sealed class AccountEligibilityTests
{
    private static AccountEligibility BuildSut(
        List<string>? allowed = null,
        List<string>? restricted = null,
        bool allowOnGroupCheckFailure = false,
        bool enforceMinimumPasswordAge = true) =>
        new(Options.Create(new PasswordChangeOptions
            {
                AllowedAdGroups = allowed,
                RestrictedAdGroups = restricted,
                AllowOnGroupCheckFailure = allowOnGroupCheckFailure,
                EnforceMinimumPasswordAge = enforceMinimumPasswordAge,
            }),
            NullLogger<AccountEligibility>.Instance,
            new ManualClock(Now));

    private static readonly DateTimeOffset Now = new(2026, 04, 16, 12, 00, 00, TimeSpan.Zero);

    private static AccountFacts ChangedAgo(TimeSpan ago, TimeSpan minimumAge) =>
        AccountFacts.WithGroups("alice", Array.Empty<string>()).WithPasswordAge(Now - ago, minimumAge);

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

    // ----- Minimum password age --------------------------------------------------------------

    [Fact]
    public void ChangedWithinTheMinimumAge_IsTooRecentlyChanged()
    {
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromHours(1), TimeSpan.FromDays(1)));

        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, result?.ErrorCode);
    }

    [Fact]
    public void ChangedPastTheMinimumAge_IsEligible()
    {
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromDays(2), TimeSpan.FromDays(1)));

        Assert.Null(result);
    }

    [Fact]
    public void ChangedExactlyAtTheMinimumAge_IsEligible()
    {
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromDays(1), TimeSpan.FromDays(1)));

        Assert.Null(result);
    }

    [Fact]
    public void MinimumAgeZero_IsEligible()
    {
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromSeconds(1), TimeSpan.Zero));

        Assert.Null(result);
    }

    [Fact]
    public void NoPasswordLastSet_IsExempt()
    {
        // No pwdLastSet: the must-change flag is set, so the user must be able to change now.
        var sut = BuildSut();

        var result = sut.Evaluate(
            AccountFacts.WithGroups("alice", Array.Empty<string>()).WithPasswordAge(null, TimeSpan.FromDays(1)));

        Assert.Null(result);
    }

    [Fact]
    public void MinimumAgeNever_WithPasswordSetAheadOfTheLocalClock_IsTooRecentlyChanged()
    {
        // The adapters report AD's "never" value as TimeSpan.MaxValue. A pwdLastSet from a DC whose
        // clock is ahead makes the elapsed time negative; the remaining time must not overflow.
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromSeconds(-5), TimeSpan.MaxValue));

        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, result?.ErrorCode);
    }

    [Fact]
    public void MinimumAgeRuleDisabled_DoesNotReadTheAge_AndBlocksNothing()
    {
        var sut = BuildSut(enforceMinimumPasswordAge: false);
        var reads = 0;

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", Array.Empty<string>())
            .ReadPasswordAgeOnDemand(
                () => { reads++; return Now - TimeSpan.FromHours(1); },
                () => { reads++; return TimeSpan.FromDays(1); }));

        Assert.Null(result);
        Assert.Equal(0, reads);
    }

    [Fact]
    public void TooRecentlyChanged_MessageQuotesElapsedPolicyAndRemainingMinutes()
    {
        var sut = BuildSut();

        var result = sut.Evaluate(ChangedAgo(TimeSpan.FromMinutes(2), TimeSpan.FromMinutes(10)));

        Assert.NotNull(result);
        Assert.Contains("2 minute(s) ago", result!.Message);
        Assert.Contains("10 minute(s)", result.Message);
        Assert.Contains("8 minute(s) remaining", result.Message);
    }

    [Fact]
    public void RestrictedGroupAndTooRecent_GroupRuleWins()
    {
        var sut = BuildSut(restricted: new() { "Domain Admins" });

        var result = sut.Evaluate(AccountFacts.WithGroups("alice", new[] { "Domain Admins" })
            .WithPasswordAge(Now - TimeSpan.FromHours(1), TimeSpan.FromDays(1)));

        Assert.Equal(ApiErrorCode.ChangeNotPermitted, result?.ErrorCode);
    }
}
