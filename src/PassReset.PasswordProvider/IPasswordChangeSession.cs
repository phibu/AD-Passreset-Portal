using System.DirectoryServices.AccountManagement;

namespace PassReset.PasswordProvider;

/// <summary>
/// One directory connection, opened by <see cref="IPasswordChangeDirectory.Open"/>.
/// </summary>
public interface IPasswordChangeSession : IDisposable
{
    /// <summary>The domain controller the connection uses, or <c>null</c> when not known.</summary>
    string? ConnectedServer { get; }

    /// <summary>Finds a user by an identity attribute.</summary>
    /// <param name="identityType">The attribute to match.</param>
    /// <param name="identityValue">The value to match.</param>
    /// <returns>The account, or <c>null</c> when no user matches.</returns>
    IPasswordChangeAccount? FindUser(IdentityType identityType, string identityValue);

    /// <summary>Finds a user by the <c>mail</c> attribute.</summary>
    /// <param name="mail">The email address to match.</param>
    /// <returns>The account, or <c>null</c> when no user matches.</returns>
    IPasswordChangeAccount? FindUserByMail(string mail);

    /// <summary>
    /// The directory's own credential check (<see cref="PrincipalContext.ValidateCredentials(string, string)"/>).
    /// </summary>
    /// <param name="userName">The user name to check, as the adapter resolved it.</param>
    /// <param name="password">The password to check.</param>
    /// <returns><c>true</c> when the directory accepts the credentials.</returns>
    bool ValidateCredentials(string userName, string password);

    /// <summary>A network logon, the second credential check.</summary>
    /// <param name="userName">The user name to log on.</param>
    /// <param name="password">The password to log on with.</param>
    /// <param name="win32Error">
    /// On failure, the Win32 error code (for example 1907, the password must change; 1330, the
    /// password expired); 0 on success.
    /// </param>
    /// <returns><c>true</c> when the logon succeeds.</returns>
    bool NetworkLogon(string userName, string password, out int win32Error);

    /// <summary>Reads the domain <c>minPwdAge</c>. Throws when the read fails.</summary>
    /// <returns>The minimum password age; <see cref="TimeSpan.Zero"/> when none is set.</returns>
    TimeSpan ReadMinimumPasswordAge();
}
