using System.DirectoryServices.AccountManagement;

namespace PassReset.PasswordProvider;

/// <summary>
/// Seam for the directory operations of a Password Change in Provider Mode, so that a test
/// can stand in for Active Directory (the <c>IPasswordChangerContract</c> suite runs against
/// <see cref="PasswordChangeProvider"/> this way). It covers only what
/// <see cref="PasswordChangeProvider.PerformPasswordChangeAsync"/> uses; it is not a general
/// <c>System.DirectoryServices</c> wrapper. The adapter keeps the check order (ADR-0004), the
/// error classification and the logging; implementations only call the directory.
/// </summary>
public interface IPasswordChangeDirectory
{
    /// <summary>
    /// Opens a directory connection for one Password Change. The caller disposes it.
    /// </summary>
    IPasswordChangeSession Open();
}

/// <summary>
/// One directory connection, opened by <see cref="IPasswordChangeDirectory.Open"/>.
/// </summary>
public interface IPasswordChangeSession : IDisposable
{
    /// <summary>The domain controller the connection uses, or <c>null</c> when not known.</summary>
    string? ConnectedServer { get; }

    /// <summary>Finds a user by <paramref name="identityType"/>; <c>null</c> when no user matches.</summary>
    IPasswordChangeAccount? FindUser(IdentityType identityType, string identityValue);

    /// <summary>Finds a user by the <c>mail</c> attribute; <c>null</c> when no user matches.</summary>
    IPasswordChangeAccount? FindUserByMail(string mail);

    /// <summary>
    /// The directory's own credential check (<see cref="PrincipalContext.ValidateCredentials(string, string)"/>).
    /// </summary>
    bool ValidateCredentials(string userName, string password);

    /// <summary>
    /// A network logon for <paramref name="userName"/>. On failure, <paramref name="win32Error"/>
    /// is the Win32 error code (for example 1907, the password must change; 1330, the password expired).
    /// </summary>
    bool NetworkLogon(string userName, string password, out int win32Error);

    /// <summary>
    /// The domain <c>minPwdAge</c>; <see cref="TimeSpan.Zero"/> when no minimum age is set.
    /// Throws when the read fails.
    /// </summary>
    TimeSpan ReadMinimumPasswordAge();
}

/// <summary>
/// The user account a Password Change works on. Every read and write throws the directory's
/// own exception types unchanged (<see cref="PasswordException"/>, COM errors, ...), so the
/// adapter classifies them as before.
/// </summary>
public interface IPasswordChangeAccount
{
    string? UserPrincipalName { get; }
    string? SamAccountName { get; }
    bool UserCannotChangePassword { get; }

    /// <summary><c>pwdLastSet</c>; <c>null</c> when the must-change-at-next-logon flag is set.</summary>
    DateTime? LastPasswordSet { get; }

    /// <summary>The names of the groups the user is a direct member of. Throws when the read fails.</summary>
    IReadOnlyList<string> GetGroupNames();

    /// <summary>The names of the user's security groups, nested included. Throws when the read fails.</summary>
    IReadOnlyList<string> GetAuthorizationGroupNames();

    void ChangePassword(string currentPassword, string newPassword);

    void Save();

    /// <summary>
    /// Clears the must-change-at-next-logon flag (<c>pwdLastSet = -1</c>). Returns <c>false</c>
    /// when the account has no <c>pwdLastSet</c> property; throws when the write fails.
    /// </summary>
    bool ClearMustChangeFlag();
}
