using System.DirectoryServices.AccountManagement;

namespace PassReset.PasswordProvider;

/// <summary>
/// The user account a Password Change works on. Every read and write throws the directory's
/// own exception types unchanged (<see cref="PasswordException"/>, COM errors, ...), so the
/// adapter classifies them as before.
/// </summary>
public interface IPasswordChangeAccount
{
    /// <summary>The account's <c>userPrincipalName</c>, or <c>null</c> when it has none.</summary>
    string? UserPrincipalName { get; }

    /// <summary>The account's <c>sAMAccountName</c>, or <c>null</c> when it has none.</summary>
    string? SamAccountName { get; }

    /// <summary>Whether the "user cannot change password" flag is set.</summary>
    bool UserCannotChangePassword { get; }

    /// <summary><c>pwdLastSet</c>; <c>null</c> when the must-change-at-next-logon flag is set.</summary>
    DateTime? LastPasswordSet { get; }

    /// <summary>Reads the groups the user is a direct member of. Throws when the read fails.</summary>
    /// <returns>The group names.</returns>
    IReadOnlyList<string> GetGroupNames();

    /// <summary>Reads the user's security groups, nested groups included. Throws when the read fails.</summary>
    /// <returns>The group names.</returns>
    IReadOnlyList<string> GetAuthorizationGroupNames();

    /// <summary>Changes the password in the directory; <see cref="Save"/> commits it.</summary>
    /// <param name="currentPassword">The user's current password.</param>
    /// <param name="newPassword">The new password.</param>
    void ChangePassword(string currentPassword, string newPassword);

    /// <summary>Commits the pending changes to the directory.</summary>
    void Save();

    /// <summary>
    /// Clears the must-change-at-next-logon flag (<c>pwdLastSet = -1</c>). Throws when the write fails.
    /// </summary>
    /// <returns><c>false</c> when the account has no <c>pwdLastSet</c> property; otherwise <c>true</c>.</returns>
    bool ClearMustChangeFlag();
}
