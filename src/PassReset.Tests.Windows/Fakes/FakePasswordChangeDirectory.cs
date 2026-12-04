using System.DirectoryServices.AccountManagement;
using PassReset.PasswordProvider;

namespace PassReset.Tests.Windows.Fakes;

/// <summary>
/// In-memory <see cref="IPasswordChangeDirectory"/> that stands in for Active Directory, so the
/// Windows adapter runs without a domain controller. Like AD, it accepts only the stored password
/// (see <see cref="FakeAccount"/> for the rules).
/// </summary>
public sealed class FakePasswordChangeDirectory : IPasswordChangeDirectory
{
    private readonly List<FakeAccount> _accounts = new();

    /// <summary>The domain <c>minPwdAge</c> that the session returns.</summary>
    public TimeSpan MinimumPasswordAge { get; set; } = TimeSpan.Zero;

    /// <summary>Adds an account that the session can find by either name.</summary>
    public FakeAccount AddAccount(string? samAccountName, string? userPrincipalName, string password)
    {
        var account = new FakeAccount(samAccountName, userPrincipalName, password);
        _accounts.Add(account);
        return account;
    }

    /// <inheritdoc />
    public IPasswordChangeSession Open() => new Session(this);

    private FakeAccount? Find(Func<FakeAccount, string?> key, string value) =>
        _accounts.FirstOrDefault(a => string.Equals(key(a), value, StringComparison.OrdinalIgnoreCase));

    private FakeAccount? FindByUserName(string userName) =>
        Find(a => a.UserPrincipalName, userName) ?? Find(a => a.SamAccountName, userName);

    private sealed class Session : IPasswordChangeSession
    {
        private readonly FakePasswordChangeDirectory _directory;

        public Session(FakePasswordChangeDirectory directory) => _directory = directory;

        public string? ConnectedServer => "dc01.corp.example.com";

        public IPasswordChangeAccount? FindUser(IdentityType identityType, string identityValue) => identityType switch
        {
            IdentityType.SamAccountName => _directory.Find(a => a.SamAccountName, identityValue),
            IdentityType.UserPrincipalName => _directory.Find(a => a.UserPrincipalName, identityValue),
            _ => throw new NotSupportedException($"The fake does not look up by {identityType}."),
        };

        // The contract fixtures seed no mail addresses, so a mail lookup finds no user.
        public IPasswordChangeAccount? FindUserByMail(string mail) => null;

        public bool ValidateCredentials(string userName, string password) =>
            _directory.FindByUserName(userName)?.ValidateCredentials(password) ?? false;

        public bool NetworkLogon(string userName, string password, out int win32Error)
        {
            if (_directory.FindByUserName(userName) is { } account)
                return account.NetworkLogon(password, out win32Error);

            win32Error = FakeAccount.ErrorLogonFailure;
            return false;
        }

        public TimeSpan ReadMinimumPasswordAge() => _directory.MinimumPasswordAge;

        public void Dispose() { }
    }
}
