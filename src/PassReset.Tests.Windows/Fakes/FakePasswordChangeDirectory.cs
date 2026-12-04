using System.DirectoryServices.AccountManagement;
using System.Runtime.InteropServices;
using PassReset.PasswordProvider;

namespace PassReset.Tests.Windows.Fakes;

/// <summary>
/// In-memory <see cref="IPasswordChangeDirectory"/> that stands in for Active Directory, so the
/// Windows adapter runs without a domain controller. Like AD, it accepts only the stored password,
/// and it rejects a weak, empty or reused new password with a <see cref="PasswordException"/>.
/// </summary>
public sealed class FakePasswordChangeDirectory : IPasswordChangeDirectory
{
    // ERROR_LOGON_FAILURE: what LogonUser reports for a wrong password.
    private const int ErrorLogonFailure = 1326;

    private readonly List<FakeAccount> _accounts = new();

    /// <summary>The domain <c>minPwdAge</c> that the session returns.</summary>
    public TimeSpan MinimumPasswordAge { get; set; } = TimeSpan.Zero;

    public FakeAccount AddAccount(string? samAccountName, string? userPrincipalName, string password)
    {
        var account = new FakeAccount(samAccountName, userPrincipalName, password);
        _accounts.Add(account);
        return account;
    }

    public IPasswordChangeSession Open() => new Session(this);

    private FakeAccount? Find(Func<FakeAccount, string?> key, string value) =>
        _accounts.FirstOrDefault(a => string.Equals(key(a), value, StringComparison.OrdinalIgnoreCase));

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

        public IPasswordChangeAccount? FindUserByMail(string mail) => null;

        public bool ValidateCredentials(string userName, string password) =>
            (_directory.Find(a => a.UserPrincipalName, userName) ?? _directory.Find(a => a.SamAccountName, userName))
                is { } account && account.HasPassword(password);

        public bool NetworkLogon(string userName, string password, out int win32Error)
        {
            // ValidateCredentials already decides; a real network logon would agree with it.
            var ok = ValidateCredentials(userName, password);
            win32Error = ok ? 0 : ErrorLogonFailure;
            return ok;
        }

        public TimeSpan ReadMinimumPasswordAge() => _directory.MinimumPasswordAge;

        public void Dispose() { }
    }
}

public sealed class FakeAccount : IPasswordChangeAccount
{
    // ERROR_INVALID_PASSWORD: AD's answer when ChangePassword gets a wrong old password.
    private const int ErrorInvalidPassword = unchecked((int)0x80070056);

    private string _password;
    private string? _pendingPassword;

    public FakeAccount(string? samAccountName, string? userPrincipalName, string password)
    {
        SamAccountName = samAccountName;
        UserPrincipalName = userPrincipalName;
        _password = password;
    }

    public string? UserPrincipalName { get; }
    public string? SamAccountName { get; }
    public bool UserCannotChangePassword { get; set; }

    /// <summary>Defaults to 30 days ago: an ordinary account, not must-change-at-next-logon.</summary>
    public DateTime? LastPasswordSet { get; set; } = DateTime.UtcNow.AddDays(-30);

    public List<string> Groups { get; } = new();

    /// <summary>When set, both group reads throw, as when AD cannot answer.</summary>
    public bool GroupReadsFail { get; set; }

    /// <summary>When set, <see cref="ChangePassword"/> throws this after the old password matches.</summary>
    public Exception? ChangePasswordFailure { get; set; }

    /// <summary>The number of saved password changes.</summary>
    public int SavedChanges { get; private set; }

    public bool HasPassword(string password) => string.Equals(_password, password, StringComparison.Ordinal);

    public IReadOnlyList<string> GetGroupNames() =>
        GroupReadsFail ? throw new PrincipalOperationException("GetGroups failed (fake)") : Groups;

    public IReadOnlyList<string> GetAuthorizationGroupNames() =>
        GroupReadsFail ? throw new PrincipalOperationException("GetAuthorizationGroups failed (fake)") : Groups;

    public void ChangePassword(string currentPassword, string newPassword)
    {
        if (!HasPassword(currentPassword))
            throw new PasswordException("The specified network password is not correct.",
                new COMException("Wrong old password (fake).", ErrorInvalidPassword));

        if (ChangePasswordFailure is not null)
            throw ChangePasswordFailure;

        // The contract's "weak" sentinel, an empty password and a reused password all
        // fail AD's complexity / history policy.
        if (newPassword.Length == 0 || newPassword == "weak" || newPassword == currentPassword)
            throw new PasswordException("The password does not meet the password policy requirements.");

        _pendingPassword = newPassword;
    }

    public void Save()
    {
        if (_pendingPassword is null) return;
        _password = _pendingPassword;
        _pendingPassword = null;
        LastPasswordSet = DateTime.UtcNow;
        SavedChanges++;
    }

    public bool ClearMustChangeFlag()
    {
        LastPasswordSet = DateTime.UtcNow;
        return true;
    }
}
