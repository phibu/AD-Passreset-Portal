using PassReset.Common.ChangeFlow;

namespace PassReset.Common.StatusFlow;

/// <summary>
/// The Status Check Flow implementation. Owns the full sequence above the Password Status
/// Reader seam. Performs no HTTP I/O and never mutates the directory.
/// </summary>
public sealed class StatusCheckFlow(
    IPasswordStatusReader reader,
    IRecaptchaVerifier recaptcha,
    ISiemService siem,
    IErrorRedactor redactor,
    IRecaptchaGateSettings settings) : IStatusCheckFlow
{
    private readonly IPasswordStatusReader _reader = reader;
    private readonly IRecaptchaVerifier _recaptcha = recaptcha;
    private readonly ISiemService _siem = siem;
    private readonly IErrorRedactor _redactor = redactor;
    private readonly IRecaptchaGateSettings _settings = settings;

    /// <inheritdoc />
    public async Task<StatusCheckOutcome> HandleAsync(StatusCheckRequest request, RequestContext context)
    {
        if (_settings.RecaptchaEnabled &&
            !await _recaptcha.VerifyAsync(request.Recaptcha, _settings.RecaptchaAction, context.ClientIp))
        {
            Audit(SiemEventType.RecaptchaFailed, "StatusRecaptchaFailed", request, context);
            return StatusCheckOutcome.Captcha(new ApiErrorItem(ApiErrorCode.InvalidCaptcha));
        }

        var status = await _reader.GetUserPasswordStatusAsync(request.Username, request.CurrentPassword);

        if (!status.Authenticated)
        {
            var code = status.Error ?? ApiErrorCode.InvalidCredentials;
            Audit(SiemEventMapping.FromErrorCode(code), $"StatusFailed:{code}", request, context);
            return StatusCheckOutcome.Failed(_redactor.Redact(new ApiErrorItem(code)));
        }

        Audit(SiemEventType.StatusChecked, "StatusChecked", request, context);
        return StatusCheckOutcome.Success(status);
    }

    private void Audit(SiemEventType eventType, string outcome, StatusCheckRequest request,
        RequestContext context) =>
        _siem.LogEvent(new AuditEvent(
            EventType: eventType,
            Outcome:   outcome,
            Username:  request.Username,
            ClientIp:  context.ClientIp,
            TraceId:   context.TraceId,
            Detail:    null));
}
