using PassReset.PasswordProvider;
using PassReset.Common;

namespace PassReset.Tests.Windows.PasswordProvider;

public class WindowsStatusDecodeTests
{
    public sealed class LargeIntegerParts
    {
        public int HighPart { get; init; }
        public int LowPart { get; init; }
    }

    [Theory]
    [InlineData(0, 0, 0L)]
    [InlineData(0, -1, 4294967295L)]
    [InlineData(1, -1, 8589934591L)]
    [InlineData(-1, 0, -4294967296L)]
    [InlineData(int.MaxValue, -1, long.MaxValue)]
    public void ConvertAdLargeInteger_CombinesSignedParts(int high, int low, long expected)
    {
        var value = new LargeIntegerParts { HighPart = high, LowPart = low };
        Assert.Equal(expected, PasswordChangeProvider.ConvertAdLargeInteger(value));
    }

    [Fact]
    public void ConvertAdLargeInteger_AcceptsNumericValues()
    {
        Assert.Equal(123L, PasswordChangeProvider.ConvertAdLargeInteger(123L));
        Assert.Equal(456L, PasswordChangeProvider.ConvertAdLargeInteger("456"));
    }

    [Fact]
    public void ConvertAdLargeInteger_FileTimeParts_DecodeToExpiry()
    {
        var expiry = new DateTimeOffset(2026, 9, 1, 0, 0, 0, TimeSpan.Zero);
        var fileTime = expiry.ToFileTime();
        var value = new LargeIntegerParts
        {
            HighPart = (int)(fileTime >> 32),
            LowPart = unchecked((int)fileTime)
        };

        var (expires, never) = PasswordChangeProvider.DecodeExpiry(
            PasswordChangeProvider.ConvertAdLargeInteger(value));

        Assert.False(never);
        Assert.Equal(expiry, expires);
    }

    [Fact]
    public void DecodeDomainMaxPasswordAge_ComParts_ReturnsExpiryInterval()
    {
        var expected = TimeSpan.FromDays(90);
        var ticks = -expected.Ticks;
        var value = new LargeIntegerParts
        {
            HighPart = (int)(ticks >> 32),
            LowPart = unchecked((int)ticks)
        };

        Assert.Equal(expected, PasswordChangeProvider.DecodeDomainMaxPasswordAge(value));
    }

    [Fact]
    public void DecodeDomainMaxPasswordAge_ZeroComParts_NeverExpires()
    {
        Assert.Equal(TimeSpan.MaxValue,
            PasswordChangeProvider.DecodeDomainMaxPasswordAge(new LargeIntegerParts()));
    }

    [Fact]
    public void DecodeDomainMaxPasswordAge_NumericValue_ReturnsExpiryInterval()
    {
        Assert.Equal(TimeSpan.FromDays(1),
            PasswordChangeProvider.DecodeDomainMaxPasswordAge(-TimeSpan.TicksPerDay));
    }

    [Fact]
    public void DecodeDomainMaxPasswordAge_MinValueComParts_NeverExpires()
    {
        var value = new LargeIntegerParts { HighPart = int.MinValue, LowPart = 0 };
        Assert.Equal(TimeSpan.MaxValue, PasswordChangeProvider.DecodeDomainMaxPasswordAge(value));
    }

    [Fact]
    public void DecodeDomainPasswordPolicy_ComAgeParts_ReturnsPolicy()
    {
        var min = -TimeSpan.FromDays(1).Ticks;
        var max = -TimeSpan.FromDays(90).Ticks;
        var minValue = new LargeIntegerParts { HighPart = (int)(min >> 32), LowPart = unchecked((int)min) };
        var maxValue = new LargeIntegerParts { HighPart = (int)(max >> 32), LowPart = unchecked((int)max) };

        var policy = PasswordChangeProvider.DecodeDomainPasswordPolicy(12, 1, 24, minValue, maxValue);

        Assert.Equal(new PasswordPolicy(12, true, 24, 1, 90), policy);
    }

    [Fact]
    public void DecodeDomainPasswordPolicy_NeverExpiresMaxAge_IsZero()
    {
        var maxValue = new LargeIntegerParts { HighPart = int.MinValue, LowPart = 0 };
        var policy = PasswordChangeProvider.DecodeDomainPasswordPolicy(8, 0, 0, 0L, maxValue);
        Assert.Equal(new PasswordPolicy(8, false, 0, 0, 0), policy);
    }

    [Fact]
    public void Decode_Zero_NeverExpires()
    {
        var (expires, never) = PasswordChangeProvider.DecodeExpiry(0);
        Assert.True(never);
        Assert.Null(expires);
    }

    [Fact]
    public void Decode_Int64Max_NeverExpires()
    {
        var (expires, never) = PasswordChangeProvider.DecodeExpiry(long.MaxValue);
        Assert.True(never);
        Assert.Null(expires);
    }

    [Fact]
    public void Decode_RealFileTime_ReturnsThatInstant()
    {
        var ft = new DateTimeOffset(2026, 9, 1, 0, 0, 0, TimeSpan.Zero).ToFileTime();
        var (expires, never) = PasswordChangeProvider.DecodeExpiry(ft);
        Assert.False(never);
        Assert.Equal(new DateTimeOffset(2026, 9, 1, 0, 0, 0, TimeSpan.Zero), expires);
    }
}
