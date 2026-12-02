using PassReset.Common.ChangeFlow;

namespace PassReset.Common.StatusFlow;

/// <summary>
/// The Status Check Flow: the full server-side sequence above the Password Status Reader
/// seam. Owns the reCAPTCHA gate, the authenticating read, Error Redaction, and the SIEM
/// audit emitted at each decision point. A sibling of the Change Flow, not a mode of it.
/// Returns a fully-resolved <see cref="StatusCheckOutcome"/>; performs no HTTP I/O.
/// </summary>
public interface IStatusCheckFlow
{
    Task<StatusCheckOutcome> HandleAsync(StatusCheckRequest request, RequestContext context);
}
