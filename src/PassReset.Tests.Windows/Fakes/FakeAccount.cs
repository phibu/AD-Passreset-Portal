using System.DirectoryServices.AccountManagement;
using System.Runtime.InteropServices;
using PassReset.PasswordProvider;

namespace PassReset.Tests.Windows.Fakes;

/// <summary>
/// An account in <see cref="FakePasswordChangeDirectory"/>. Like AD, it accepts only the stored
/// password, and it rejects a weak, empty or reused new password with a <see cref="PasswordException"/>.
/// </summary>
public sealed class FakeAccount : IPasswordChangeAccount
{
    /// <summary>ERROR_LOGON_FAILURE: what <c>LogonUser</c> reports for a wrong password.</summary>
    public const int ErrorLogonFailure = 1326;

    /// <summary>ERROR_PASSWORD_EXPIRED: <c>LogonUser</c> with a correct, expired password.</summary>
    public const int ErrorPasswordExpired = 1330;

    /// <summary>ERROR_PASSWORD_MUST_CHANGE: <c>LogonUser</c> with a correct password that must change.</summary>
    public const int ErrorPasswordMustChange = 1907;

    /// <summary>The contract's sentinel for a new password that fails the directory's complexity policy.</summary>
    public const string WeakPassword = "weak";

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

    /// <summary>When set, <see cref="GetGroupNames"/> throws, as when AD cannot answer.</summary>
    public bool GetGroupsFails { get; set; }

    /// <summary>When set, <see cref="GetAuthorizationGroupNames"/> throws, as when AD cannot answer.</summary>
    public bool GetAuthorizationGroupsFails { get; set; }

    /// <summary>
    /// When set, the correct password is expired or must change: the directory's credential check
    /// rejects it, and the network logon fails with this Win32 error
    /// (<see cref="ErrorPasswordExpired"/> or <see cref="ErrorPasswordMustChange"/>).
    /// </summary>
    public int? CorrectPasswordLogonError { get; set; }

    /// <summary>When set, <see cref="ChangePassword"/> throws this after the old password matches.</summary>
    public Exception? ChangePasswordFailure { get; set; }

    /// <summary>The number of saved password changes.</summary>
    public int SavedChanges { get; private set; }

    /// <summary>Whether <see cref="ClearMustChangeFlag"/> ran.</summary>
    public bool MustChangeFlagCleared { get; private set; }

    public bool HasPassword(string password) => string.Equals(_password, password, StringComparison.Ordinal);

    internal bool ValidateCredentials(string password) =>
        HasPassword(password) && CorrectPasswordLogonError is null;

    internal bool NetworkLogon(string password, out int win32Error)
    {
        if (!HasPassword(password))
        {
            win32Error = ErrorLogonFailure;
            return false;
        }

        win32Error = CorrectPasswordLogonError ?? 0;
        return CorrectPasswordLogonError is null;
    }

    public IReadOnlyList<string> GetGroupNames() =>
        GetGroupsFails ? throw new PrincipalOperationException("GetGroups failed (fake)") : Groups;

    public IReadOnlyList<string> GetAuthorizationGroupNames() =>
        GetAuthorizationGroupsFails ? throw new PrincipalOperationException("GetAuthorizationGroups failed (fake)") : Groups;

    public void ChangePassword(string currentPassword, string newPassword)
    {
        if (!HasPassword(currentPassword))
            throw new PasswordException("The specified network password is not correct.",
                new COMException("Wrong old password (fake).", ErrorInvalidPassword));

        if (ChangePasswordFailure is not null)
            throw ChangePasswordFailure;

        // The weak sentinel, an empty password and a reused password all fail AD's
        // complexity / history policy.
        if (newPassword.Length == 0 || newPassword == WeakPassword || newPassword == currentPassword)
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
        MustChangeFlagCleared = true;
        return true;
    }
}
