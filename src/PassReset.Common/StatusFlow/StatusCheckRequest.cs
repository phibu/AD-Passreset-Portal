namespace PassReset.Common.StatusFlow;

/// <summary>
/// The validated inputs to a Status Check, mapped by the controller from its
/// framework-bound model after ModelState validation has already passed.
/// </summary>
public sealed record StatusCheckRequest(string Username, string CurrentPassword)
{
    /// <summary>The reCAPTCHA token from the client (empty when reCAPTCHA is disabled).</summary>
    public string Recaptcha { get; init; } = string.Empty;
}
