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
    /// <returns>The open connection.</returns>
    IPasswordChangeSession Open();
}
