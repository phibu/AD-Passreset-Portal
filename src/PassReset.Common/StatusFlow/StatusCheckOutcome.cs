namespace PassReset.Common.StatusFlow;

/// <summary>How the Status Check Flow concluded — drives the controller's HTTP mapping.</summary>
public enum StatusCheckDisposition
{
    /// <summary>The user authenticated; <see cref="StatusCheckOutcome.Status"/> carries the result.</summary>
    Ok,
    /// <summary>reCAPTCHA verification failed.</summary>
    CaptchaRejected,
    /// <summary>The authenticating bind failed (the reader returned an error).</summary>
    CheckFailed,
}

/// <summary>
/// The full result of running the Status Check Flow. The <see cref="Error"/> is ALREADY
/// redacted per the Error Redaction seam — the controller serializes it verbatim.
/// </summary>
public sealed record StatusCheckOutcome(
    StatusCheckDisposition Disposition,
    ApiErrorItem? Error,
    PasswordStatus? Status)
{
    /// <summary>The user authenticated; carries the resolved <paramref name="status"/>.</summary>
    public static StatusCheckOutcome Success(PasswordStatus status) =>
        new(StatusCheckDisposition.Ok, null, status);

    /// <summary>The reCAPTCHA gate rejected the request.</summary>
    public static StatusCheckOutcome Captcha(ApiErrorItem error) =>
        new(StatusCheckDisposition.CaptchaRejected, error, null);

    /// <summary>The authenticating bind failed; <paramref name="error"/> is already redacted.</summary>
    public static StatusCheckOutcome Failed(ApiErrorItem error) =>
        new(StatusCheckDisposition.CheckFailed, error, null);
}
