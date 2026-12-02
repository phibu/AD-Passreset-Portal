using Microsoft.Extensions.Configuration;

namespace PassReset.Web.Configuration;

/// <summary>
/// Startup warnings for settings that PassReset no longer supports. A removed key still binds
/// without error (the options binder ignores unknown keys), so an operator who still turns one
/// on is told here that it has no effect.
/// </summary>
internal static class RemovedSettings
{
    private const string AllowSetPasswordFallbackKey = "PasswordChangeOptions:AllowSetPasswordFallback";

    internal static IReadOnlyList<string> Warnings(IConfiguration configuration)
    {
        var warnings = new List<string>();
        if (configuration.GetValue<bool>(AllowSetPasswordFallbackKey))
        {
            warnings.Add(
                "PasswordChangeOptions.AllowSetPasswordFallback was removed in 2.2.0 and has no effect. " +
                "Password changes always use the user's current password. Remove the key from appsettings.Production.json.");
        }
        return warnings;
    }
}
