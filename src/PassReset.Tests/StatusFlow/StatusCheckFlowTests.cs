using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeFlow;
using PassReset.Common.StatusFlow;
using Xunit;

namespace PassReset.Tests.StatusFlow;

public class StatusCheckFlowTests
{
    private sealed class TestGateSettings : IRecaptchaGateSettings
    {
        public bool RecaptchaEnabled { get; init; }
        public string RecaptchaAction { get; init; } = "change_password";
    }

    // Mirrors the production rule without IHostEnvironment (cf. ErrorRedactorTests).
    private sealed class ProductionRuleRedactor : IErrorRedactor
    {
        public ApiErrorItem Redact(ApiErrorItem error) =>
            IErrorRedactor.IsAccountEnumerationCode(error.ErrorCode)
                ? new ApiErrorItem(ApiErrorCode.Generic, error.Message)
                : error;
    }

    private static StatusCheckRequest Req(string user = "alice", string cur = "OldPass1!") =>
        new(user, cur) { Recaptcha = "tok" };

    private static RequestContext Ctx() => new(ClientIp: "10.0.0.1", TraceId: "trace-123");

    private static (StatusCheckFlow flow, IPasswordStatusReader reader, IRecaptchaVerifier recaptcha,
        ISiemService siem) Build(IRecaptchaGateSettings settings, IErrorRedactor? redactor = null)
    {
        var reader = Substitute.For<IPasswordStatusReader>();
        var recaptcha = Substitute.For<IRecaptchaVerifier>();
        var siem = Substitute.For<ISiemService>();
        var flow = new StatusCheckFlow(reader, recaptcha, siem, redactor ?? new ProductionRuleRedactor(), settings);
        return (flow, reader, recaptcha, siem);
    }

    [Fact]
    public async Task RecaptchaFails_ReturnsCaptchaRejected_WithoutReadingStatus()
    {
        var (flow, reader, recaptcha, siem) = Build(new TestGateSettings { RecaptchaEnabled = true });
        recaptcha.VerifyAsync("tok", "change_password", "10.0.0.1").Returns(false);

        var outcome = await flow.HandleAsync(Req(), Ctx());

        Assert.Equal(StatusCheckDisposition.CaptchaRejected, outcome.Disposition);
        Assert.Equal(ApiErrorCode.InvalidCaptcha, outcome.Error!.ErrorCode);
        await reader.DidNotReceiveWithAnyArgs().GetUserPasswordStatusAsync(default!, default!);
        siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == SiemEventType.RecaptchaFailed &&
            e.Outcome == "StatusRecaptchaFailed" &&
            e.Username == "alice" && e.ClientIp == "10.0.0.1" && e.TraceId == "trace-123"));
    }

    [Fact]
    public async Task RecaptchaDisabled_SkipsVerifier()
    {
        var (flow, reader, recaptcha, _) = Build(new TestGateSettings { RecaptchaEnabled = false });
        reader.GetUserPasswordStatusAsync(default!, default!).ReturnsForAnyArgs(
            new PasswordStatus(true, null, null, true, ExpirySource.Resolved, null));

        var outcome = await flow.HandleAsync(Req(), Ctx());

        Assert.Equal(StatusCheckDisposition.Ok, outcome.Disposition);
        await recaptcha.DidNotReceiveWithAnyArgs().VerifyAsync(default!, default!, default!);
    }

    [Fact]
    public async Task Authenticated_ReturnsOk_WithStatus_AndEmitsStatusChecked()
    {
        var (flow, reader, _, siem) = Build(new TestGateSettings());
        var status = new PasswordStatus(
            Authenticated: true, Error: null,
            ExpiresUtc: new DateTimeOffset(2027, 1, 15, 8, 0, 0, TimeSpan.Zero),
            NeverExpires: false, Source: ExpirySource.Resolved, Policy: null);
        reader.GetUserPasswordStatusAsync("alice", "OldPass1!").Returns(status);

        var outcome = await flow.HandleAsync(Req(), Ctx());

        Assert.Equal(StatusCheckDisposition.Ok, outcome.Disposition);
        Assert.Null(outcome.Error);
        Assert.Same(status, outcome.Status);
        siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == SiemEventType.StatusChecked && e.Outcome == "StatusChecked"));
    }

    private static PasswordStatus Failure(ApiErrorCode? code) =>
        new(Authenticated: false, Error: code, ExpiresUtc: null, NeverExpires: false,
            Source: ExpirySource.Unknown, Policy: null);

    [Theory]
    [InlineData(ApiErrorCode.InvalidCredentials, SiemEventType.InvalidCredentials)]
    [InlineData(ApiErrorCode.UserNotFound,       SiemEventType.UserNotFound)]
    [InlineData(ApiErrorCode.PortalLockout,      SiemEventType.PortalLockout)]
    [InlineData(ApiErrorCode.ApproachingLockout, SiemEventType.ApproachingLockout)]
    [InlineData(ApiErrorCode.ChangeNotPermitted, SiemEventType.ChangeNotPermitted)]
    [InlineData(ApiErrorCode.Generic,            SiemEventType.Generic)]
    public async Task BindFails_AuditsPreciseEvent_ForEachCode(ApiErrorCode code, SiemEventType expected)
    {
        var (flow, reader, _, siem) = Build(new TestGateSettings());
        reader.GetUserPasswordStatusAsync(default!, default!).ReturnsForAnyArgs(Failure(code));

        var outcome = await flow.HandleAsync(Req(), Ctx());

        Assert.Equal(StatusCheckDisposition.CheckFailed, outcome.Disposition);
        Assert.Null(outcome.Status);
        siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == expected && e.Outcome == $"StatusFailed:{code}" &&
            e.Username == "alice" && e.TraceId == "trace-123"));
        siem.DidNotReceive().LogEvent(Arg.Is<AuditEvent>(e => e.EventType == SiemEventType.StatusChecked));
    }

    [Fact]
    public async Task BindFails_WithoutCode_TreatedAsInvalidCredentials()
    {
        var (flow, reader, _, siem) = Build(new TestGateSettings());
        reader.GetUserPasswordStatusAsync(default!, default!).ReturnsForAnyArgs(Failure(null));

        await flow.HandleAsync(Req(), Ctx());

        siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e =>
            e.EventType == SiemEventType.InvalidCredentials && e.Outcome == "StatusFailed:InvalidCredentials"));
    }

    [Theory]
    [InlineData(ApiErrorCode.InvalidCredentials, ApiErrorCode.Generic)]
    [InlineData(ApiErrorCode.UserNotFound,       ApiErrorCode.Generic)]
    [InlineData(ApiErrorCode.PortalLockout,      ApiErrorCode.PortalLockout)]
    [InlineData(ApiErrorCode.ApproachingLockout, ApiErrorCode.ApproachingLockout)]
    public async Task BindFails_UnderProductionRule_WireErrorRedacted_SiemKeepsPreciseCode(
        ApiErrorCode code, ApiErrorCode expectedOnWire)
    {
        var (flow, reader, _, siem) = Build(new TestGateSettings(), new ProductionRuleRedactor());
        reader.GetUserPasswordStatusAsync(default!, default!).ReturnsForAnyArgs(Failure(code));

        var outcome = await flow.HandleAsync(Req(), Ctx());

        Assert.Equal(expectedOnWire, outcome.Error!.ErrorCode);
        siem.Received(1).LogEvent(Arg.Is<AuditEvent>(e => e.Outcome == $"StatusFailed:{code}"));
    }
}
