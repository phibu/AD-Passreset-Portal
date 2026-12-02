namespace PassReset.Common;

/// <summary>
/// The one error-code → SIEM event mapping, shared by the Change Flow and the Status Check
/// Flow. SIEM keeps the precise code even when Error Redaction collapses it on the wire.
/// </summary>
public static class SiemEventMapping
{
    /// <summary>Returns the SIEM event type that audits a failure with <paramref name="code"/>.</summary>
    public static SiemEventType FromErrorCode(ApiErrorCode code) => code switch
    {
        ApiErrorCode.InvalidCredentials => SiemEventType.InvalidCredentials,
        ApiErrorCode.UserNotFound       => SiemEventType.UserNotFound,
        ApiErrorCode.PortalLockout      => SiemEventType.PortalLockout,
        ApiErrorCode.ApproachingLockout => SiemEventType.ApproachingLockout,
        ApiErrorCode.ChangeNotPermitted => SiemEventType.ChangeNotPermitted,
        _                               => SiemEventType.Generic,
    };
}
