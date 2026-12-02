using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;
using PassReset.Common;
using PassReset.Common.ChangeEligibility;
using Xunit;

namespace PassReset.Tests.ChangeEligibility;

public sealed class ChangeEligibilityPasswordChangeProviderTests : IDisposable
{
    private readonly IPasswordChanger _inner = Substitute.For<IPasswordChanger>();
    private readonly IPwnedPasswordChecker _pwned = Substitute.For<IPwnedPasswordChecker>();
    private readonly IPasswordStatusReader _policyReader = Substitute.For<IPasswordStatusReader>();
    private readonly MemoryCache _cache = new(new MemoryCacheOptions());

    public ChangeEligibilityPasswordChangeProviderTests()
    {
        _pwned.IsPwnedPasswordAsync(Arg.Any<string>()).Returns(false);
        GivenMinLength(8);
    }

    public void Dispose() => _cache.Dispose();

    private void GivenMinLength(int minLength) =>
        _policyReader.GetEffectivePasswordPolicyAsync()
            .Returns(new PasswordPolicy(minLength, true, 24, 1, 42));

    private ChangeEligibilityPasswordChangeProvider BuildSut(bool failOpen = false) =>
        new(_inner,
            _pwned,
            new PasswordPolicyCache(_cache, _policyReader),
            Options.Create(new PasswordChangeOptions { FailOpenOnPwnedCheckUnavailable = failOpen }),
            NullLogger<ChangeEligibilityPasswordChangeProvider>.Instance);

    [Fact]
    public async Task PasswordBelowMinimumLength_IsRejectedBeforeTheDirectoryWrite()
    {
        GivenMinLength(12);
        var sut = BuildSut();

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "Short1!x");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.ComplexPassword, result!.ErrorCode);
        await _inner.DidNotReceiveWithAnyArgs().PerformPasswordChangeAsync(default!, default!, default!);
    }

    [Fact]
    public async Task BreachedPassword_IsRejectedWithPwnedPassword()
    {
        _pwned.IsPwnedPasswordAsync("Password123!").Returns(true);
        var sut = BuildSut();

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "Password123!");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.PwnedPassword, result!.ErrorCode);
        await _inner.DidNotReceiveWithAnyArgs().PerformPasswordChangeAsync(default!, default!, default!);
    }

    [Fact]
    public async Task PwnedCheckUnavailable_FailClosed_BlocksTheChange()
    {
        _pwned.IsPwnedPasswordAsync(Arg.Any<string>()).Returns((bool?)null);
        var sut = BuildSut(failOpen: false);

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "Correct-Horse-42");

        Assert.NotNull(result);
        Assert.Equal(ApiErrorCode.PwnedPasswordCheckFailed, result!.ErrorCode);
        await _inner.DidNotReceiveWithAnyArgs().PerformPasswordChangeAsync(default!, default!, default!);
    }

    [Fact]
    public async Task PwnedCheckUnavailable_FailOpen_LetsTheChangeThrough()
    {
        _pwned.IsPwnedPasswordAsync(Arg.Any<string>()).Returns((bool?)null);
        var sut = BuildSut(failOpen: true);

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "Correct-Horse-42");

        Assert.Null(result);
        await _inner.Received(1).PerformPasswordChangeAsync("alice", "old", "Correct-Horse-42");
    }

    [Fact]
    public async Task EligiblePassword_ReturnsTheDirectoryResult()
    {
        var directoryError = new ApiErrorItem(ApiErrorCode.InvalidCredentials);
        _inner.PerformPasswordChangeAsync("alice", "old", "Correct-Horse-42").Returns(directoryError);
        var sut = BuildSut();

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "Correct-Horse-42");

        Assert.Same(directoryError, result);
    }

    [Fact]
    public async Task PolicyUnreadable_SkipsTheLengthCheckAndLeavesItToTheDirectory()
    {
        _policyReader.GetEffectivePasswordPolicyAsync().Returns((PasswordPolicy?)null);
        var sut = BuildSut();

        var result = await sut.PerformPasswordChangeAsync("alice", "old", "abc");

        Assert.Null(result);
        await _inner.Received(1).PerformPasswordChangeAsync("alice", "old", "abc");
    }
}
