using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using PassReset.Common;
using PassReset.Tests.Fakes;

namespace PassReset.Tests.Common;

/// <summary>
/// The lockout decorator's in-memory store: what an eviction sweep removes and keeps, and
/// the hard upper bound on entries. Drives the decorator through its public seam plus the
/// internal <see cref="LockoutPasswordChangeProvider.SweepEntries"/> (the timer's callback).
/// </summary>
public class LockoutStoreTests
{
    private const string Bad = "wrong";
    private const int Threshold = 3;
    private static readonly TimeSpan Window = TimeSpan.FromMinutes(30);

    /// <summary>Every bind fails with a wrong password.</summary>
    private sealed class AlwaysWrong : IPasswordChanger
    {
        public Task<ApiErrorItem?> PerformPasswordChangeAsync(string username, string currentPassword, string newPassword) =>
            Task.FromResult<ApiErrorItem?>(new ApiErrorItem(ApiErrorCode.InvalidCredentials));
    }

    private static (LockoutPasswordChangeProvider Lockout, ManualClock Clock) Build()
    {
        var clock = new ManualClock(new DateTimeOffset(2026, 12, 2, 8, 0, 0, TimeSpan.Zero));
        var lockout = new LockoutPasswordChangeProvider(
            new AlwaysWrong(),
            Substitute.For<IPasswordStatusReader>(),
            Options.Create(new PasswordChangeOptions { PortalLockoutThreshold = Threshold, PortalLockoutWindow = Window }),
            NullLogger<LockoutPasswordChangeProvider>.Instance,
            clock);
        return (lockout, clock);
    }

    private static Task<ApiErrorItem?> Fail(LockoutPasswordChangeProvider lockout, string user) =>
        lockout.PerformPasswordChangeAsync(user, Bad, "new");

    private static async Task Flood(LockoutPasswordChangeProvider lockout, string prefix, int count)
    {
        for (var i = 0; i < count; i++)
            await Fail(lockout, $"{prefix}{i}");
    }

    [Fact]
    public async Task Sweep_RemovesExpiredEntriesFirst_AndKeepsLiveOnes()
    {
        var (lockout, clock) = Build();
        await Flood(lockout, "old", LockoutPasswordChangeProvider.SoftCap);
        clock.Advance(Window);                       // every "old" entry is now expired
        await Fail(lockout, "bob");
        await Fail(lockout, "bob");                  // bob: 2 of 3, live

        lockout.SweepEntries();

        Assert.Equal(1, lockout.ActiveEntries);
        Assert.Equal(ApiErrorCode.ApproachingLockout, (await Fail(lockout, "bob"))?.ErrorCode);
    }

    [Fact]
    public async Task Sweep_OverTheSoftCap_EvictsOldestEntriesBelowTheThreshold_DownTo75Percent()
    {
        var (lockout, clock) = Build();
        await Fail(lockout, "carol");
        await Fail(lockout, "carol");                // carol: 2 of 3, the oldest entry
        clock.Advance(TimeSpan.FromSeconds(1));
        await Flood(lockout, "new", LockoutPasswordChangeProvider.SoftCap);

        lockout.SweepEntries();

        Assert.Equal(LockoutPasswordChangeProvider.SoftCap * 3 / 4, lockout.ActiveEntries);
        // carol's partial count was evicted, so her next failure starts a new count.
        Assert.Equal(ApiErrorCode.InvalidCredentials, (await Fail(lockout, "carol"))?.ErrorCode);
    }

    [Fact]
    public async Task Sweep_WhenLockedEntriesAloneExceedTheSoftCap_KeepsThemAll()
    {
        var (lockout, _) = Build();
        var locked = LockoutPasswordChangeProvider.SoftCap + 10;
        for (var round = 0; round < Threshold; round++)
            await Flood(lockout, "locked", locked);

        lockout.SweepEntries();

        Assert.Equal(locked, lockout.ActiveEntries);
        Assert.Equal(ApiErrorCode.PortalLockout, (await Fail(lockout, "locked0"))?.ErrorCode);
    }

    [Fact]
    public async Task AtTheHardCap_ANewUsernameIsStillCounted_WhenEntriesBelowTheThresholdCanBeEvicted()
    {
        var (lockout, _) = Build();
        await Flood(lockout, "flood", LockoutPasswordChangeProvider.HardCap);

        await Fail(lockout, "erin");
        await Fail(lockout, "erin");
        var third = await Fail(lockout, "erin");

        Assert.Equal(ApiErrorCode.ApproachingLockout, third?.ErrorCode);
        Assert.True(lockout.ActiveEntries <= LockoutPasswordChangeProvider.HardCap);
    }

    [Fact]
    public async Task AtTheHardCap_WhenLockedEntriesFillTheStore_ANewUsernameIsNotStored_AndLockoutsKeepCounting()
    {
        var (lockout, _) = Build();
        for (var round = 0; round < Threshold; round++)
            await Flood(lockout, "locked", LockoutPasswordChangeProvider.HardCap);

        var newcomer = await Fail(lockout, "erin");

        Assert.Equal(LockoutPasswordChangeProvider.HardCap, lockout.ActiveEntries);
        Assert.Equal(ApiErrorCode.InvalidCredentials, newcomer?.ErrorCode);
        Assert.Equal(ApiErrorCode.PortalLockout, (await Fail(lockout, "locked0"))?.ErrorCode);
    }
}
