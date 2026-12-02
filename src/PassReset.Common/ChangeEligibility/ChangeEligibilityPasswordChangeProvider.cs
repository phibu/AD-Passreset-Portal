using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace PassReset.Common.ChangeEligibility;

/// <summary>
/// Change Eligibility: provider-neutral decorator around <see cref="IPasswordChanger"/> that
/// rejects a new password before the directory write when it is shorter than the AD minimum
/// length or appears in the HaveIBeenPwned breach corpus. Runs for every Provider Mode, so a
/// Windows and an LDAP deployment reject the same passwords with the same error codes.
/// </summary>
public sealed class ChangeEligibilityPasswordChangeProvider : IPasswordChanger
{
    private readonly IPasswordChanger _inner;
    private readonly IPwnedPasswordChecker _pwned;
    private readonly PasswordPolicyCache _policy;
    private readonly IOptions<PasswordChangeOptions> _options;
    private readonly ILogger<ChangeEligibilityPasswordChangeProvider> _log;

    /// <summary>Wraps a Password Changer with the Change Eligibility rules.</summary>
    /// <param name="inner">The Password Changer to call when the new password is eligible.</param>
    /// <param name="pwned">The online HaveIBeenPwned checker (a disabled checker reports "not pwned").</param>
    /// <param name="policy">Source of the effective AD policy that supplies the minimum length.</param>
    /// <param name="options">Supplies <see cref="PasswordChangeOptions.FailOpenOnPwnedCheckUnavailable"/>.</param>
    /// <param name="log">Logger. Rejections log the username, never the password.</param>
    public ChangeEligibilityPasswordChangeProvider(
        IPasswordChanger inner,
        IPwnedPasswordChecker pwned,
        PasswordPolicyCache policy,
        IOptions<PasswordChangeOptions> options,
        ILogger<ChangeEligibilityPasswordChangeProvider> log)
    {
        _inner = inner;
        _pwned = pwned;
        _policy = policy;
        _options = options;
        _log = log;
    }

    /// <summary>
    /// Rejects a new password shorter than the AD minimum length (<see cref="ApiErrorCode.ComplexPassword"/>)
    /// or found in HaveIBeenPwned (<see cref="ApiErrorCode.PwnedPassword"/>). When the HIBP API is
    /// unreachable, blocks with <see cref="ApiErrorCode.PwnedPasswordCheckFailed"/> unless fail-open is
    /// configured. When the policy is unreadable, the length check is skipped and AD enforces it on the write.
    /// Otherwise returns the inner Password Changer's result.
    /// </summary>
    public async Task<ApiErrorItem?> PerformPasswordChangeAsync(
        string username, string currentPassword, string newPassword)
    {
        var policy = await _policy.GetOrFetchAsync().ConfigureAwait(false);
        if (policy is not null && newPassword.Length < policy.MinLength)
        {
            _log.LogWarning(
                "New password for {Username} is shorter than the AD minimum password length ({Min})",
                username, policy.MinLength);
            return new ApiErrorItem(ApiErrorCode.ComplexPassword);
        }

        var pwned = await _pwned.IsPwnedPasswordAsync(newPassword).ConfigureAwait(false);
        if (pwned == true)
        {
            _log.LogWarning("New password for {Username} is publicly known (HaveIBeenPwned)", username);
            return new ApiErrorItem(ApiErrorCode.PwnedPassword);
        }
        if (pwned is null)
        {
            if (!_options.Value.FailOpenOnPwnedCheckUnavailable)
            {
                _log.LogWarning(
                    "HaveIBeenPwned API was unreachable for user {Username} — password change blocked", username);
                return new ApiErrorItem(ApiErrorCode.PwnedPasswordCheckFailed);
            }
            _log.LogWarning(
                "HaveIBeenPwned API was unreachable for user {Username} — breach check skipped (fail-open)", username);
        }

        return await _inner.PerformPasswordChangeAsync(username, currentPassword, newPassword)
            .ConfigureAwait(false);
    }
}
