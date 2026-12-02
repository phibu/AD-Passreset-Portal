using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeFlow;
using PassReset.Common.StatusFlow;
using Xunit;

namespace PassReset.Tests.StatusFlow;

/// <summary>
/// Ticket 02 / ADR-0002: a Status Check bind with a wrong current password counts toward the
/// same per-account Portal Lockout as a Password Change. Drives the real Change Flow and
/// Status Check Flow over ONE lockout decorator, as Program.cs wires them.
/// </summary>
public class StatusCheckLockoutTests
{
    private const string User = "alice";
    private const string Good = "Correct1!";
    private const string Bad  = "Wrong1!";
    private const int Threshold = 3;
    private static readonly TimeSpan Window = TimeSpan.FromMinutes(30);

    /// <summary>
    /// Directory stand-in: one account (<see cref="User"/>) whose current password is
    /// <see cref="Good"/>. Any other username does not exist.
    /// </summary>
    private sealed class StubAdapter : IPasswordChanger, IPasswordStatusReader
    {
        public int Binds { get; private set; }

        public Task<ApiErrorItem?> PerformPasswordChangeAsync(string username, string currentPassword, string newPassword)
        {
            Binds++;
            if (username != User) return Task.FromResult<ApiErrorItem?>(new ApiErrorItem(ApiErrorCode.UserNotFound));
            return Task.FromResult(currentPassword == Good ? null : new ApiErrorItem(ApiErrorCode.InvalidCredentials));
        }

        public Task<PasswordStatus> GetUserPasswordStatusAsync(string username, string currentPassword)
        {
            Binds++;
            if (username != User) return Task.FromResult(PasswordStatus.Failed(ApiErrorCode.UserNotFound));
            return Task.FromResult(currentPassword == Good
                ? new PasswordStatus(true, null, null, true, ExpirySource.Resolved, null)
                : PasswordStatus.Failed(ApiErrorCode.InvalidCredentials));
        }

        public Task<PasswordPolicy?> GetEffectivePasswordPolicyAsync() => Task.FromResult<PasswordPolicy?>(null);
    }

    private sealed class ManualClock(DateTimeOffset start) : TimeProvider
    {
        private DateTimeOffset _now = start;
        public override DateTimeOffset GetUtcNow() => _now;
        public void Advance(TimeSpan by) => _now += by;
    }

    private sealed class PassthroughRedactor : IErrorRedactor
    {
        public ApiErrorItem Redact(ApiErrorItem error) => error;
    }

    private sealed class Settings : IChangeFlowSettings
    {
        public int MinimumDistance => 0;
        public bool RecaptchaEnabled => false;
        public string RecaptchaAction => "change_password";
        public bool NotificationEnabled => false;
    }

    private sealed record Harness(
        ChangePasswordFlow Change, StatusCheckFlow Status, StubAdapter Adapter, ISiemService Siem, ManualClock Clock,
        LockoutPasswordChangeProvider Lockout);

    private static Harness Build()
    {
        var adapter = new StubAdapter();
        var clock = new ManualClock(new DateTimeOffset(2026, 12, 2, 8, 0, 0, TimeSpan.Zero));
        var options = Options.Create(new PasswordChangeOptions
        {
            PortalLockoutThreshold = Threshold,
            PortalLockoutWindow    = Window,
        });
        var lockout = new LockoutPasswordChangeProvider(adapter, adapter, options,
            NullLogger<LockoutPasswordChangeProvider>.Instance, clock);

        var siem = Substitute.For<ISiemService>();
        var recaptcha = Substitute.For<IRecaptchaVerifier>();
        var settings = new Settings();
        var change = new ChangePasswordFlow(lockout, recaptcha, siem, new PassthroughRedactor(), settings);
        var status = new StatusCheckFlow(lockout, recaptcha, siem, new PassthroughRedactor(), settings,
            NullLogger<StatusCheckFlow>.Instance);
        return new Harness(change, status, adapter, siem, clock, lockout);
    }

    private static RequestContext Ctx() => new(ClientIp: "10.0.0.1", TraceId: "trace-1");

    private static Task<StatusCheckOutcome> Check(Harness h, string password, string user = User) =>
        h.Status.HandleAsync(new StatusCheckRequest(user, password) { Recaptcha = "tok" }, Ctx());

    private static Task<ChangePasswordOutcome> Change(Harness h, string password, string user = User) =>
        h.Change.HandleAsync(new ChangePasswordRequest(user, password, "BrandNewP@ss123") { Recaptcha = "tok" }, Ctx());

    [Fact]
    public async Task FailedStatusChecks_WarnAtThreshold_ThenLockOutWithoutBinding()
    {
        var h = Build();

        var first  = await Check(h, Bad);
        var second = await Check(h, Bad);
        var third  = await Check(h, Bad);
        var bindsBeforeLock = h.Adapter.Binds;
        var fourth = await Check(h, Bad);

        Assert.Equal(ApiErrorCode.InvalidCredentials, first.Error?.ErrorCode);
        Assert.Equal(ApiErrorCode.InvalidCredentials, second.Error?.ErrorCode);
        Assert.Equal(ApiErrorCode.ApproachingLockout, third.Error?.ErrorCode);
        Assert.Equal(StatusCheckDisposition.CheckFailed, fourth.Disposition);
        Assert.Equal(ApiErrorCode.PortalLockout, fourth.Error?.ErrorCode);
        Assert.Equal(bindsBeforeLock, h.Adapter.Binds);
    }

    [Fact]
    public async Task FailuresFromBothFlows_ShareOneCounter_AndLockBothFlows()
    {
        var h = Build();

        await Check(h, Bad);
        await Change(h, Bad);
        var third = await Check(h, Bad);

        var change = await Change(h, Good);
        var status = await Check(h, Good);

        Assert.Equal(ApiErrorCode.ApproachingLockout, third.Error?.ErrorCode);
        Assert.Equal(Disposition.ChangeFailed, change.Disposition);
        Assert.Equal(ApiErrorCode.PortalLockout, change.Error?.ErrorCode);
        Assert.Equal(ApiErrorCode.PortalLockout, status.Error?.ErrorCode);
        h.Siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == SiemEventType.PortalLockout && e.Outcome == "Failed:PortalLockout"));
        h.Siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == SiemEventType.PortalLockout && e.Outcome == "StatusFailed:PortalLockout"));
    }

    [Fact]
    public async Task ChangeFailures_LockTheStatusCheck()
    {
        var h = Build();

        for (var i = 0; i < Threshold; i++)
            await Change(h, Bad);
        var status = await Check(h, Good);

        Assert.Equal(StatusCheckDisposition.CheckFailed, status.Disposition);
        Assert.Equal(ApiErrorCode.PortalLockout, status.Error?.ErrorCode);
    }

    [Fact]
    public async Task SuccessfulStatusCheck_DoesNotResetTheCounter()
    {
        var h = Build();

        await Change(h, Bad);
        await Change(h, Bad);
        var ok = await Check(h, Good);
        var third = await Change(h, Bad);

        Assert.Equal(StatusCheckDisposition.Ok, ok.Disposition);
        Assert.Equal(ApiErrorCode.ApproachingLockout, third.Error?.ErrorCode);
    }

    [Fact]
    public async Task SuccessfulPasswordChange_StillResetsTheCounter_ForBothFlows()
    {
        var h = Build();

        await Check(h, Bad);
        await Check(h, Bad);
        var changed = await Change(h, Good);
        var after = await Check(h, Bad);

        Assert.Equal(Disposition.Ok, changed.Disposition);
        Assert.Equal(ApiErrorCode.InvalidCredentials, after.Error?.ErrorCode);
    }

    [Fact]
    public async Task LockoutWindowExpiry_UnlocksBothFlows()
    {
        var h = Build();
        for (var i = 0; i < Threshold; i++)
            await Check(h, Bad);
        Assert.Equal(ApiErrorCode.PortalLockout, (await Check(h, Good)).Error?.ErrorCode);

        h.Clock.Advance(Window);

        var status = await Check(h, Good);
        var change = await Change(h, Good);
        Assert.Equal(StatusCheckDisposition.Ok, status.Disposition);
        Assert.Equal(Disposition.Ok, change.Disposition);
    }

    [Fact]
    public async Task NonCredentialStatusFailures_AreNotCounted()
    {
        var h = Build();
        var reader = Substitute.For<IPasswordStatusReader>();
        reader.GetUserPasswordStatusAsync(default!, default!).ReturnsForAnyArgs(
            PasswordStatus.Failed(ApiErrorCode.Generic));
        var lockout = new LockoutPasswordChangeProvider(h.Adapter, reader,
            Options.Create(new PasswordChangeOptions { PortalLockoutThreshold = Threshold, PortalLockoutWindow = Window }),
            NullLogger<LockoutPasswordChangeProvider>.Instance);

        for (var i = 0; i < Threshold + 1; i++)
            Assert.Equal(ApiErrorCode.Generic, (await lockout.GetUserPasswordStatusAsync(User, Bad)).Error);
    }

    /// <summary>One failure each for <paramref name="count"/> distinct usernames.</summary>
    private static async Task Flood(Harness h, int count)
    {
        for (var i = 0; i < count; i++)
            await h.Lockout.PerformPasswordChangeAsync($"flood{i}", Bad, "BrandNewP@ss123");
    }

    [Fact]
    public async Task Sweep_OverTheSoftCap_KeepsAnActiveLockout()
    {
        var h = Build();
        for (var i = 0; i < Threshold; i++)
            await Check(h, Bad);
        h.Clock.Advance(TimeSpan.FromSeconds(1)); // the locked entry is now the oldest

        await Flood(h, LockoutPasswordChangeProvider.SoftCap + 1);
        h.Lockout.SweepEntries();

        Assert.Equal(ApiErrorCode.PortalLockout, (await Check(h, Good)).Error?.ErrorCode);
        Assert.Equal(ApiErrorCode.PortalLockout, (await Change(h, Good)).Error?.ErrorCode);
    }

    private const string Unknown = "nobody";

    [Fact]
    public async Task UnknownUser_StatusChecks_GetTheSameLockoutSequenceAsARealAccount()
    {
        var h = Build();

        var codes = new List<ApiErrorCode?>();
        for (var i = 0; i < Threshold + 1; i++)
            codes.Add((await Check(h, Bad, Unknown)).Error?.ErrorCode);

        Assert.Equal(
            [ApiErrorCode.UserNotFound, ApiErrorCode.UserNotFound, ApiErrorCode.ApproachingLockout, ApiErrorCode.PortalLockout],
            codes);
    }

    [Fact]
    public async Task UnknownUser_Changes_GetTheSameLockoutSequenceAsARealAccount()
    {
        var h = Build();

        var codes = new List<ApiErrorCode?>();
        for (var i = 0; i < Threshold + 1; i++)
            codes.Add((await Change(h, Bad, Unknown)).Error?.ErrorCode);

        Assert.Equal(
            [ApiErrorCode.UserNotFound, ApiErrorCode.UserNotFound, ApiErrorCode.ApproachingLockout, ApiErrorCode.PortalLockout],
            codes);
    }

    [Fact]
    public async Task UnknownUser_SiemKeepsThePreciseCodeForEachCountedFailure()
    {
        var h = Build();

        await Check(h, Bad, Unknown);
        await Change(h, Bad, Unknown);

        h.Siem.Received(2).LogEvent(Arg.Is<AuditEvent>(e => e.EventType == SiemEventType.UserNotFound));
        h.Siem.DidNotReceive().LogEvent(Arg.Is<AuditEvent>(e => e.EventType == SiemEventType.InvalidCredentials));
    }
}
