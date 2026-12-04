using System.DirectoryServices;
using System.DirectoryServices.AccountManagement;
using System.DirectoryServices.ActiveDirectory;
using Microsoft.Extensions.Logging;
using PassReset.Common;

namespace PassReset.PasswordProvider;

/// <summary>
/// The connection code that <see cref="PasswordChangeProvider"/> and the production
/// <see cref="PrincipalPasswordChangeDirectory"/> share, so it lives in one place.
/// </summary>
internal static class WindowsDirectoryConnection
{
    /// <summary>
    /// Creates the domain <see cref="PrincipalContext"/>: the automatic context, or the configured
    /// LDAP host with the service account. The caller disposes it.
    /// </summary>
    public static PrincipalContext AcquirePrincipalContext(
        IPrincipalContextFactory contextFactory, PasswordChangeOptions options, ILogger logger)
    {
        if (options.UseAutomaticContext)
        {
            logger.LogDebug("Acquiring domain context via AutomaticContext");
            return contextFactory.CreateDomainContext();
        }

        var server = $"{options.LdapHostnames.First()}:{options.LdapPort}";
        logger.LogDebug("Acquiring domain context for {Server} (SSL={UseSsl})", server, options.LdapUseSsl);

        var contextOptions = options.LdapUseSsl
            ? ContextOptions.Negotiate | ContextOptions.SecureSocketLayer
            : ContextOptions.Negotiate;

        return contextFactory.CreateDomainContext(
            server: server,
            container: null,
            options: contextOptions,
            username: options.LdapUsername,
            password: options.LdapPassword);
    }

    /// <summary>
    /// Opens the domain root <see cref="DirectoryEntry"/>, to read domain policy attributes.
    /// The caller disposes it.
    /// </summary>
    public static DirectoryEntry AcquireDomainEntry(PasswordChangeOptions options)
    {
        if (options.UseAutomaticContext)
            return Domain.GetCurrentDomain().GetDirectoryEntry();

        var scheme   = options.LdapUseSsl ? "LDAPS" : "LDAP";
        var authType = options.LdapUseSsl ? AuthenticationTypes.SecureSocketsLayer : AuthenticationTypes.Secure;
        return new DirectoryEntry(
            $"{scheme}://{options.LdapHostnames.First()}:{options.LdapPort}",
            options.LdapUsername,
            options.LdapPassword,
            authType);
    }

    /// <summary>Finds a user by the <c>mail</c> attribute; <c>null</c> when no user matches.</summary>
    public static UserPrincipal? FindByMail(PrincipalContext ctx, string mail)
    {
        // mail is not a native IdentityType — use query-by-example via PrincipalSearcher.
        using var template = new UserPrincipal(ctx) { EmailAddress = mail };
        using var searcher = new PrincipalSearcher(template);
        return searcher.FindOne() as UserPrincipal;
    }

    /// <summary>
    /// A network logon through <c>LogonUser</c>. On failure, <paramref name="win32Error"/> is the
    /// Win32 error code; on success it is 0.
    /// </summary>
    public static bool NetworkLogon(string userName, string password, out int win32Error)
    {
        if (NativeMethods.LogonUser(userName, string.Empty, password,
                NativeMethods.LogonTypes.Network, NativeMethods.LogonProviders.Default, out var token))
        {
            token.Dispose();
            win32Error = 0;
            return true;
        }

        win32Error = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        return false;
    }
}
