namespace PassReset.Common.ChangeFlow;

/// <summary>
/// The reCAPTCHA gate configuration shared by the Change Flow and the Status Check Flow.
/// One settings adapter supplies it, so neither flow re-derives the enabled/key check.
/// </summary>
public interface IRecaptchaGateSettings
{
    /// <summary>True when reCAPTCHA verification should run (enabled AND a private key is configured).</summary>
    bool RecaptchaEnabled { get; }

    /// <summary>The expected reCAPTCHA action (e.g. "change_password").</summary>
    string RecaptchaAction { get; }
}
