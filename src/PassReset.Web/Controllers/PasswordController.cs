using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.RateLimiting;
using Microsoft.Extensions.Options;
using PassReset.Common;
using PassReset.Common.ChangeFlow;
using PassReset.Common.StatusFlow;
using PassReset.Web.Models;
using PassReset.Web.Services;

namespace PassReset.Web.Controllers;

/// <summary>
/// Handles password change requests and exposes client configuration.
/// Rate-limited to 5 requests per 5 minutes per IP on the POST endpoint.
/// </summary>
[ApiController]
[Route("api/[controller]")]
public sealed class PasswordController : ControllerBase
{
    private readonly IDirectoryUserReader _directoryReader;
    private readonly IEmailService _emailService;
    private readonly ISiemService _siemService;
    private readonly IOptions<ClientSettings> _clientSettings;
    private readonly IOptions<EmailNotificationSettings> _emailNotifSettings;
    private readonly PasswordPolicyCache _policyCache;
    private readonly IPwnedPasswordChecker _pwnedChecker;
    private readonly PasswordChangeOptions _passwordOptions;
    private readonly ILogger<PasswordController> _logger;
    private readonly IChangePasswordFlow _changeFlow;
    private readonly IStatusCheckFlow _statusFlow;

    // Pre-compiled 5-char hex regex for pwned-check prefix validation.
    private static readonly Regex Sha1PrefixRegex =
        new("^[a-fA-F0-9]{5}$", RegexOptions.Compiled);

    public PasswordController(
        IDirectoryUserReader directoryReader,
        IEmailService emailService,
        ISiemService siemService,
        IOptions<ClientSettings> clientSettings,
        IOptions<EmailNotificationSettings> emailNotifSettings,
        PasswordPolicyCache policyCache,
        IPwnedPasswordChecker pwnedChecker,
        IOptions<PasswordChangeOptions> passwordOptions,
        IChangePasswordFlow changeFlow,
        IStatusCheckFlow statusFlow,
        ILogger<PasswordController> logger)
    {
        _directoryReader    = directoryReader;
        _emailService       = emailService;
        _siemService        = siemService;
        _clientSettings     = clientSettings;
        _emailNotifSettings = emailNotifSettings;
        _policyCache        = policyCache;
        _pwnedChecker       = pwnedChecker;
        _passwordOptions    = passwordOptions.Value;
        _changeFlow         = changeFlow;
        _statusFlow         = statusFlow;
        _logger             = logger;
    }

    /// <summary>
    /// Returns the client-facing configuration (UI strings, feature flags, reCAPTCHA site key).
    /// GET /api/password
    /// </summary>
    [HttpGet]
    [ProducesResponseType(StatusCodes.Status200OK)]
    public IActionResult Get() => Ok(_clientSettings.Value);

    /// <summary>
    /// Returns the effective default-domain password policy from RootDSE (FEAT-002).
    /// Returns 404 when ShowAdPasswordPolicy is disabled or the AD query fails — the UI
    /// fails closed and renders nothing.
    /// </summary>
    [HttpGet("policy")]
    [EnableRateLimiting("password-fixed-window")]
    [ProducesResponseType(StatusCodes.Status200OK)]
    [ProducesResponseType(StatusCodes.Status404NotFound)]
    public async Task<IActionResult> GetPolicyAsync()
    {
        if (!_clientSettings.Value.ShowAdPasswordPolicy) return NotFound();
        var policy = await _policyCache.GetOrFetchAsync();
        return policy is null ? NotFound() : Ok(policy);
    }

    /// <summary>
    /// FEAT-004: HIBP k-anonymity pre-check.
    /// Accepts a 5-char SHA-1 hex prefix, proxies to the HIBP range API, and returns
    /// the raw suffix list. The client performs the suffix match locally so the server
    /// never learns which suffix matched. Plaintext never leaves the browser.
    /// Rate-limited via the <c>pwned-check-window</c> policy (20/5min/IP).
    /// Honors <see cref="PasswordChangeOptions.FailOpenOnPwnedCheckUnavailable"/>.
    /// Returns 404 when the online check is off (<see cref="PasswordChangeOptions.RemotePwnedCheckEnabled"/>
    /// is false), like <c>GET policy</c> when its feature is off: the client treats 404 as "feature off"
    /// and shows no indicator. No outbound call is made.
    /// POST /api/password/pwned-check
    /// </summary>
    [HttpPost("pwned-check")]
    [EnableRateLimiting("pwned-check-window")]
    [RequestSizeLimit(64)]
    [ProducesResponseType(StatusCodes.Status200OK)]
    [ProducesResponseType(StatusCodes.Status404NotFound)]
    [ProducesResponseType(StatusCodes.Status400BadRequest)]
    [ProducesResponseType(StatusCodes.Status429TooManyRequests)]
    [ProducesResponseType(StatusCodes.Status503ServiceUnavailable)]
    public async Task<IActionResult> PwnedCheckAsync([FromBody] PwnedCheckRequest req, CancellationToken ct)
    {
        if (!_passwordOptions.RemotePwnedCheckEnabled)
            return NotFound();

        if (req is null || req.Prefix is null || req.Prefix.Length != 5 || !Sha1PrefixRegex.IsMatch(req.Prefix))
            return BadRequest();

        var clientIp = HttpContext.Connection.RemoteIpAddress?.ToString() ?? "unknown";

        var (body, unavailable) = await _pwnedChecker.FetchRangeAsync(req.Prefix, ct);
        if (unavailable)
        {
            _siemService.LogEvent(
                SiemEventType.Generic,
                "pwned-check",
                clientIp,
                $"HIBP range fetch unavailable; FailOpen={_passwordOptions.FailOpenOnPwnedCheckUnavailable}");

            if (_passwordOptions.FailOpenOnPwnedCheckUnavailable)
                return Ok(new { suffixes = string.Empty, unavailable = true });

            return StatusCode(StatusCodes.Status503ServiceUnavailable,
                new { suffixes = string.Empty, unavailable = true });
        }

        return Ok(new { suffixes = body, unavailable = false });
    }

    /// <summary>
    /// Changes the password for the specified user account.
    /// POST /api/password
    /// </summary>
    [HttpPost]
    [EnableRateLimiting("password-fixed-window")]
    [RequestSizeLimit(8192)]
    [ProducesResponseType(StatusCodes.Status200OK)]
    [ProducesResponseType(StatusCodes.Status400BadRequest)]
    [ProducesResponseType(StatusCodes.Status429TooManyRequests)]
    public async Task<IActionResult> PostAsync([FromBody] ChangePasswordModel model)
    {
        var clientIp = HttpContext.Connection.RemoteIpAddress?.ToString() ?? "unknown";

        if (!ModelState.IsValid)
        {
            _siemService.LogEvent(SiemEventType.ValidationFailed, model.Username, clientIp);
            return BadRequest(ApiResult.FromModelStateErrors(ModelState));
        }

        var traceId = System.Diagnostics.Activity.Current?.TraceId.ToString() ?? "unknown";
        using var requestScope = _logger.BeginScope(new Dictionary<string, object>
        {
            ["Username"] = model.Username,
            ["TraceId"]  = traceId,
            ["ClientIp"] = clientIp,
        });

        var request = new ChangePasswordRequest(
            Username:        model.Username,
            CurrentPassword: model.CurrentPassword,
            NewPassword:     model.NewPassword)
        {
            Recaptcha = model.Recaptcha,
        };

        var outcome = await _changeFlow.HandleAsync(request, new RequestContext(clientIp, traceId));

        if (outcome.Disposition == Disposition.CaptchaRejected)
            return BadRequest(ApiResult.InvalidCaptcha());   // pre-flow wire shape (payload "Invalid Recaptcha")

        if (outcome.Disposition != Disposition.Ok)
        {
            var result = new ApiResult();
            result.Errors.Add(outcome.Error!);   // already redacted by the flow's IErrorRedactor
            return BadRequest(result);
        }

        if (outcome.Notification is { } notify)
            FireNotification(notify);

        return Ok(new ApiResult(outcome.SuccessMessage));
    }

    /// <summary>
    /// Fire-and-forget password-changed email. The directory lookup + templating run OFF the
    /// HTTP response path (Task.Run) so SMTP/LDAP latency never blocks the response — identical
    /// to the pre-refactor behavior.
    /// </summary>
    private void FireNotification(NotificationRequest notify)
    {
        var emailSvc = _emailService;
        var notifCfg = _emailNotifSettings.Value;
        var directoryReader = _directoryReader;

        _ = Task.Run(async () =>
        {
            var emailAddress = directoryReader.GetUserEmail(notify.Username);
            if (string.IsNullOrWhiteSpace(emailAddress)) return;

            var body = notifCfg.BodyTemplate
                .Replace("{Username}",  notify.Username,  StringComparison.Ordinal)
                .Replace("{Timestamp}", notify.Timestamp, StringComparison.Ordinal)
                .Replace("{IpAddress}", notify.ClientIp,  StringComparison.Ordinal);

            await emailSvc.SendAsync(emailAddress, notify.Username, notifCfg.Subject, body);
        });
    }

    /// <summary>
    /// Status Check (v2.1): authenticate with the current password and return resolved
    /// expiry + live policy WITHOUT changing anything. A thin adapter: the Status Check Flow
    /// owns the reCAPTCHA gate, Error Redaction (STAB-013) and the SIEM audit.
    /// POST /api/password/status
    /// </summary>
    [HttpPost("status")]
    [EnableRateLimiting("status-fixed-window")]
    [RequestSizeLimit(4096)]
    [ProducesResponseType(StatusCodes.Status200OK)]
    [ProducesResponseType(StatusCodes.Status400BadRequest)]
    [ProducesResponseType(StatusCodes.Status429TooManyRequests)]
    public async Task<IActionResult> StatusAsync([FromBody] StatusCheckModel model)
    {
        var clientIp = HttpContext.Connection.RemoteIpAddress?.ToString() ?? "unknown";

        var traceId = System.Diagnostics.Activity.Current?.TraceId.ToString() ?? "unknown";

        if (!ModelState.IsValid)
        {
            _logger.LogInformation(
                "PasswordChange outcome={Outcome} user={User} ip={Ip}",
                "StatusValidationFailed", LogSanitizer.ForLog(model.Username), clientIp);
            _siemService.LogEvent(new AuditEvent(
                EventType: SiemEventType.ValidationFailed,
                Outcome:   "StatusValidationFailed",
                Username:  model.Username,
                ClientIp:  clientIp,
                TraceId:   traceId,
                Detail:    null));
            return BadRequest(ApiResult.FromModelStateErrors(ModelState));
        }

        var request = new StatusCheckRequest(model.Username, model.CurrentPassword)
        {
            Recaptcha = model.Recaptcha,
        };

        var outcome = await _statusFlow.HandleAsync(request, new RequestContext(clientIp, traceId));

        if (outcome.Disposition == StatusCheckDisposition.CaptchaRejected)
            return BadRequest(ApiResult.InvalidCaptcha());   // pre-flow wire shape (payload "Invalid Recaptcha")

        if (outcome.Disposition != StatusCheckDisposition.Ok)
        {
            var result = new ApiResult();
            result.Errors.Add(outcome.Error!);   // already redacted by the flow's IErrorRedactor
            return BadRequest(result);
        }

        var status = outcome.Status!;
        return Ok(new StatusResponse(
            Authenticated: true,
            ExpiresUtc:    status.ExpiresUtc?.UtcDateTime.ToString("o"),
            NeverExpires:  status.NeverExpires,
            Source:        status.Source.ToString(),
            Policy:        status.Policy));
    }
}
