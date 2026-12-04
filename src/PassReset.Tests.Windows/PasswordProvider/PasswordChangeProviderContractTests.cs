using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using PassReset.Common.LocalPolicy;
using PassReset.PasswordProvider;
using PassReset.Tests.Contracts;
using PassReset.Tests.Windows.Fakes;

namespace PassReset.Tests.Windows.PasswordProvider;

/// <summary>
/// Runs the shared <see cref="IPasswordChangerContract"/> against the Windows Provider Mode
/// adapter (<see cref="PasswordChangeProvider"/>) wired to a <see cref="FakePasswordChangeDirectory"/>,
/// so the Windows and LDAP adapters are held to the same behaviour, ADR-0004 included.
/// </summary>
public sealed class PasswordChangeProviderContractTests : IPasswordChangerContract
{
    private const string Domain = "corp.example.com";

    // xUnit creates a fresh class instance per test, so each test gets its own directory.
    private readonly FakePasswordChangeDirectory _directory = new();

    protected override IPasswordChanger CreateProvider() => Build(restrictedGroup: null);

    protected override IPasswordChanger CreateProviderRestricting(string group) => Build(group);

    protected override IPasswordChanger CreateProviderEnforcingMinimumAge()
    {
        _directory.MinimumPasswordAge = TimeSpan.FromDays(1);
        return Build(restrictedGroup: null, enforceMinimumAge: true);
    }

    private IPasswordChanger Build(string? restrictedGroup, bool enforceMinimumAge = false)
    {
        var opts = new PasswordChangeOptions
        {
            AllowedUsernameAttributes = new[] { "samaccountname", "userprincipalname", "mail" },
            DefaultDomain = Domain,
            EnforceMinimumPasswordAge = enforceMinimumAge,
            RestrictedAdGroups = restrictedGroup is null ? null : new() { restrictedGroup },
        };
        return new PasswordChangeProvider(
            NullLogger<PasswordChangeProvider>.Instance,
            Options.Create(opts),
            Substitute.For<IPrincipalContextFactory>(), // not used on the change path
            _directory,
            new AccountEligibility(Options.Create(opts), NullLogger<AccountEligibility>.Instance));
    }

    protected override TestUser SeedUser(string username, string currentPassword) =>
        SeedUserInGroups(username, currentPassword);

    protected override TestUser SeedUserInGroups(string username, string currentPassword, params string[] groups)
    {
        var account = Seed(username, currentPassword);
        account.Groups.AddRange(groups);
        return new TestUser(username, currentPassword);
    }

    protected override TestUser SeedUserChangedRecently(string username, string currentPassword)
    {
        Seed(username, currentPassword).LastPasswordSet = DateTime.UtcNow.AddHours(-1);
        return new TestUser(username, currentPassword);
    }

    private FakeAccount Seed(string username, string currentPassword) =>
        // A UPN-style username is seeded with no sAMAccountName match, so the adapter must
        // fall through past the sAMAccountName lookup to the UPN lookup.
        username.Contains('@')
            ? _directory.AddAccount(samAccountName: null, userPrincipalName: username, currentPassword)
            : _directory.AddAccount(username, $"{username}@{Domain}", currentPassword);

    protected override IPasswordChanger SeedBannedWord(string term)
    {
        var path = Path.Combine(Path.GetTempPath(), $"banned_{Guid.NewGuid():N}.txt");
        File.WriteAllText(path, term);

        var banned = new BannedWordsChecker(
            new LocalPolicyOptions { BannedWordsPath = path },
            NullLogger<BannedWordsChecker>.Instance);
        var pwned = new LocalPwnedPasswordsChecker(
            new LocalPolicyOptions { LocalPwnedPasswordsPath = null },
            NullLogger<LocalPwnedPasswordsChecker>.Instance);

        return new LocalPolicyPasswordChangeProvider(
            CreateProvider(),
            banned,
            pwned,
            NullLogger<LocalPolicyPasswordChangeProvider>.Instance);
    }
}
