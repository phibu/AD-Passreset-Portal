using System.DirectoryServices.Protocols;

namespace PassReset.PasswordProvider.Ldap;

/// <summary>
/// Thin adapter over <see cref="LdapConnection"/> to isolate the LDAP I/O surface for testing.
/// The fake <c>FakeLdapSession</c> used in unit + contract tests implements this interface
/// to script directory behavior without a live AD.
/// </summary>
public interface ILdapSession : IDisposable
{
    /// <summary>
    /// Bind to the configured directory using the service account credentials supplied at construction.
    /// Throws <see cref="LdapException"/> on auth failure; also throws <see cref="DirectoryOperationException"/> on non-auth server errors.
    /// </summary>
    void Bind();

    /// <summary>
    /// Execute a <see cref="SearchRequest"/> and return the full response. Callers MUST check
    /// <see cref="DirectoryResponse.ResultCode"/> before reading <see cref="SearchResponse.Entries"/>.
    /// </summary>
    SearchResponse Search(SearchRequest request);

    /// <summary>
    /// Execute a <see cref="ModifyRequest"/> (including the unicodePwd atomic-change pattern).
    /// Throws <see cref="DirectoryOperationException"/> on server-side rejection so callers can
    /// inspect <see cref="DirectoryResponse.ResultCode"/> and the Win32 extended error code.
    /// </summary>
    ModifyResponse Modify(ModifyRequest request);

    /// <summary>
    /// Root DSE attributes (<c>defaultNamingContext</c>, <c>dnsHostName</c>, etc.).
    /// Convenience: returns <c>null</c> if the root DSE query fails. Catches and suppresses any <see cref="LdapException"/> or <see cref="DirectoryOperationException"/>; never propagates.
    /// </summary>
    SearchResultEntry? RootDse { get; }

    /// <summary>
    /// Attempts a read-only authenticating bind with the supplied user DN + password on a
    /// fresh connection (does not disturb the service-account connection). Returns true on
    /// success, false on authentication failure. Used by the Status Check to verify the
    /// user's current password without a destructive modify.
    /// </summary>
    bool TryBindAsUser(string userDn, string password);

    /// <summary>
    /// Checks the user's current password before a Password Change, with an authenticating
    /// bind on a fresh connection (does not disturb the service-account connection). Unlike
    /// <see cref="TryBindAsUser"/>, an expired or must-change password counts as
    /// <see cref="UserPasswordCheck.Correct"/> (those users must still be able to change it), and
    /// a server or transport fault is <see cref="UserPasswordCheck.Unavailable"/>, not a wrong password.
    /// </summary>
    /// <param name="userDn">The resolved distinguished name of the user.</param>
    /// <param name="password">The current password to check.</param>
    /// <returns>Correct, Wrong or Unavailable (see <see cref="LdapErrorMapping.ClassifyUserBindFailure"/>).</returns>
    UserPasswordCheck CheckUserPassword(string userDn, string password);
}
