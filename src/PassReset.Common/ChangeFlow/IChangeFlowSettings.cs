namespace PassReset.Common.ChangeFlow;

/// <summary>
/// The flat subset of configuration the Change Flow needs, decoupled from the Web
/// ClientSettings shape. The controller/DI adapts IOptions&lt;ClientSettings&gt; to this.
/// The reCAPTCHA gate members come from <see cref="IRecaptchaGateSettings"/>, shared with
/// the Status Check Flow.
/// </summary>
public interface IChangeFlowSettings : IRecaptchaGateSettings
{
    /// <summary>Minimum Levenshtein distance between old and new password (0 disables the check).</summary>
    int MinimumDistance { get; }

    /// <summary>True when a password-changed notification should be requested on success.</summary>
    bool NotificationEnabled { get; }
}
