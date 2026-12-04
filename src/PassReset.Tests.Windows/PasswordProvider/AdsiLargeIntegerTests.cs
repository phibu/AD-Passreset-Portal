using System.Reflection;
using System.Runtime.InteropServices;
using PassReset.PasswordProvider;

namespace PassReset.Tests.Windows.PasswordProvider;

/// <summary>
/// Issue #140: ADSI returns a LargeInteger attribute (minPwdAge, maxPwdAge) as a COM
/// IADsLargeInteger, not as a long. The helper must read both shapes.
/// </summary>
public class AdsiLargeIntegerTests
{
    // AD stores 1 day as -864000000000 (negative 100-ns interval).
    // 0xFFFFFF36_D5964000: HighPart = -202 (0xFFFFFF36), LowPart = -711573504 (0xD5964000).
    // The negative LowPart catches a sign-extending combine.
    private const long OneDayRaw = -864_000_000_000L;

    /// <summary>Same shape as IADsLargeInteger: two int properties.</summary>
    private sealed class ComShapedLargeInteger(int highPart, int lowPart)
    {
        public int HighPart { get; } = highPart;
        public int LowPart { get; } = lowPart;
    }

    [Fact]
    public void ComShapedValue_CombinesHighAndLowPart()
    {
        var value = new ComShapedLargeInteger(highPart: -202, lowPart: -711573504);

        Assert.Equal(OneDayRaw, AdsiLargeInteger.ToInt64(value));
    }

    [Fact]
    public void RealComLargeInteger_CombinesHighAndLowPart()
    {
        // The ActiveDs "LargeInteger" coclass is the type that DirectoryEntry returns for
        // minPwdAge/maxPwdAge. It needs no domain to create.
        var comType = Type.GetTypeFromProgID("LargeInteger", throwOnError: true)!;
        var value = Activator.CreateInstance(comType)!;
        try
        {
            comType.InvokeMember("HighPart", BindingFlags.SetProperty, null, value, [-202]);
            comType.InvokeMember("LowPart", BindingFlags.SetProperty, null, value, [-711573504]);

            Assert.Equal(OneDayRaw, AdsiLargeInteger.ToInt64(value));
        }
        finally
        {
            Marshal.ReleaseComObject(value);
        }
    }

    [Fact]
    public void LongValue_ReturnsItUnchanged()
    {
        Assert.Equal(OneDayRaw, AdsiLargeInteger.ToInt64(OneDayRaw));
    }

    [Fact]
    public void MissingValue_ReturnsNull()
    {
        Assert.Null(AdsiLargeInteger.ToInt64(null));
    }

    [Fact]
    public void UnknownShape_Throws()
    {
        // A silent fallback for an unknown shape is how #140 stayed hidden.
        Assert.Throws<InvalidCastException>(() => AdsiLargeInteger.ToInt64("not a large integer"));
    }

    [Fact]
    public void UnknownComShape_Throws()
    {
        // IDispatch reports a missing member as COMException DISP_E_UNKNOWNNAME, not MissingMethodException.
        var comType = Type.GetTypeFromProgID("Scripting.Dictionary", throwOnError: true)!;
        var value = Activator.CreateInstance(comType)!;
        try
        {
            Assert.Throws<InvalidCastException>(() => AdsiLargeInteger.ToInt64(value));
        }
        finally
        {
            Marshal.ReleaseComObject(value);
        }
    }

    [Fact]
    public void ToInterval_ComShapedNegativeInterval_ReturnsPositiveTimeSpan()
    {
        var value = new ComShapedLargeInteger(highPart: -202, lowPart: -711573504);

        Assert.Equal(TimeSpan.FromDays(1), AdsiLargeInteger.ToInterval(value));
    }

    [Fact]
    public void ToInterval_NeverValue_ReturnsMaxValue()
    {
        // AD stores "never" (for example maxPwdAge with "passwords never expire") as
        // 0x8000000000000000. Math.Abs(long.MinValue) throws, so it needs its own case.
        var value = new ComShapedLargeInteger(highPart: int.MinValue, lowPart: 0);

        Assert.Equal(TimeSpan.MaxValue, AdsiLargeInteger.ToInterval(value));
    }

    [Fact]
    public void ToInterval_MissingValue_ReturnsNull()
    {
        Assert.Null(AdsiLargeInteger.ToInterval(null));
    }
}
