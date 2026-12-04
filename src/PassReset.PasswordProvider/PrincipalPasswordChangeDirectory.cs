using System.DirectoryServices;
using System.DirectoryServices.AccountManagement;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using PassReset.Common;

namespace PassReset.PasswordProvider;

/// <summary>
/// Production <see cref="IPasswordChangeDirectory"/>: calls the real BCL and native APIs.
/// Contains no decisions; <see cref="PasswordChangeProvider"/> keeps the check order,
/// the error classification and the logging.
/// </summary>
public sealed class PrincipalPasswordChangeDirectory : IPasswordChangeDirectory
{
    private readonly PasswordChangeOptions _options;
    private readonly IPrincipalContextFactory _contextFactory;
    private readonly ILogger<PrincipalPasswordChangeDirectory> _logger;

    /// <summary>Creates the production directory.</summary>
    /// <param name="options">The connection settings (automatic context or explicit LDAP host and service account).</param>
    /// <param name="contextFactory">Creates the <see cref="PrincipalContext"/> and finds users in it.</param>
    /// <param name="logger">Logs the connection steps.</param>
    public PrincipalPasswordChangeDirectory(
        IOptions<PasswordChangeOptions> options,
        IPrincipalContextFactory contextFactory,
        ILogger<PrincipalPasswordChangeDirectory> logger)
    {
        _options = options.Value;
        _contextFactory = contextFactory;
        _logger = logger;
    }

    /// <inheritdoc />
    public IPasswordChangeSession Open() =>
        new Session(
            WindowsDirectoryConnection.AcquirePrincipalContext(_contextFactory, _options, _logger),
            _contextFactory,
            _options);

    private sealed class Session : IPasswordChangeSession
    {
        private readonly PrincipalContext _context;
        private readonly IPrincipalContextFactory _contextFactory;
        private readonly PasswordChangeOptions _options;

        public Session(PrincipalContext context, IPrincipalContextFactory contextFactory, PasswordChangeOptions options)
        {
            _context = context;
            _contextFactory = contextFactory;
            _options = options;
        }

        public string? ConnectedServer => _context.ConnectedServer;

        public IPasswordChangeAccount? FindUser(IdentityType identityType, string identityValue) =>
            Wrap(_contextFactory.FindUser(_context, identityType, identityValue));

        public IPasswordChangeAccount? FindUserByMail(string mail) =>
            Wrap(WindowsDirectoryConnection.FindByMail(_context, mail));

        public bool ValidateCredentials(string userName, string password) =>
            _context.ValidateCredentials(userName, password);

        public bool NetworkLogon(string userName, string password, out int win32Error) =>
            WindowsDirectoryConnection.NetworkLogon(userName, password, out win32Error);

        public TimeSpan ReadMinimumPasswordAge()
        {
            using var entry = WindowsDirectoryConnection.AcquireDomainEntry(_options);
            var rawValue = entry.Properties["minPwdAge"].Value;

            // minPwdAge is stored as a negative 100-nanosecond interval; 0 means no minimum age
            return rawValue is long ticks ? TimeSpan.FromTicks(Math.Abs(ticks)) : TimeSpan.Zero;
        }

        public void Dispose() => _context.Dispose();

        private static Account? Wrap(UserPrincipal? user) => user is null ? null : new Account(user);
    }

    private sealed class Account : IPasswordChangeAccount
    {
        private readonly UserPrincipal _user;

        public Account(UserPrincipal user) => _user = user;

        public string? UserPrincipalName => _user.UserPrincipalName;
        public string? SamAccountName => _user.SamAccountName;
        public bool UserCannotChangePassword => _user.UserCannotChangePassword;
        public DateTime? LastPasswordSet => _user.LastPasswordSet;

        // Materialise here: PrincipalSearchResult enumerates lazily and can throw then.
        public IReadOnlyList<string> GetGroupNames() => _user.GetGroups().Select(g => g.Name).ToList();

        public IReadOnlyList<string> GetAuthorizationGroupNames() =>
            _user.GetAuthorizationGroups().Select(g => g.Name).ToList();

        public void ChangePassword(string currentPassword, string newPassword) =>
            _user.ChangePassword(currentPassword, newPassword);

        public void Save() => _user.Save();

        public bool ClearMustChangeFlag()
        {
            var entry = (DirectoryEntry)_user.GetUnderlyingObject();
            var prop  = entry.Properties["pwdLastSet"];
            if (prop == null)
                return false;

            prop.Value = -1;
            entry.CommitChanges();
            return true;
        }
    }
}
