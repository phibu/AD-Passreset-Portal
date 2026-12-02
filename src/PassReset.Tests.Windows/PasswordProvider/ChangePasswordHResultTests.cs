using System.DirectoryServices.AccountManagement;
using System.Runtime.InteropServices;
using PassReset.Common;
using PassReset.PasswordProvider;

namespace PassReset.Tests.Windows.PasswordProvider;

/// <summary>
/// STAB-004: the HResult classifier maps E_ACCESSDENIED / DS_CONSTRAINT_VIOLATION to
/// PasswordTooRecentlyChanged regardless of whether the exception arrived as a COMException
/// or an UnauthorizedAccessException. Pure helper → no live AD needed.
/// </summary>
public class ChangePasswordHResultTests
{
    private const int E_ACCESSDENIED = unchecked((int)0x80070005);
    private const int ERROR_DS_CONSTRAINT_VIOLATION = unchecked((int)0x8007202F);

    [Fact]
    public void AccessDenied_MapsToPasswordTooRecentlyChanged()
    {
        var code = PasswordChangeProvider.ClassifyChangePasswordHResult(E_ACCESSDENIED);
        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, code);
    }

    [Fact]
    public void ConstraintViolation_MapsToPasswordTooRecentlyChanged()
    {
        var code = PasswordChangeProvider.ClassifyChangePasswordHResult(ERROR_DS_CONSTRAINT_VIOLATION);
        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, code);
    }

    [Fact]
    public void UnknownHResult_MapsToNull()
    {
        var code = PasswordChangeProvider.ClassifyChangePasswordHResult(unchecked((int)0x80070057)); // E_INVALIDARG
        Assert.Null(code);
    }

    [Fact]
    public void MapUnauthorizedAccess_AccessDenied_ThrowsPasswordTooRecentlyChanged()
    {
        var ex = new UnauthorizedAccessException("denied")
        { HResult = unchecked((int)0x80070005) };

        var thrown = Assert.Throws<ApiErrorException>(() =>
            PasswordChangeProvider.MapUnauthorizedAccess(ex));
        Assert.Equal(ApiErrorCode.PasswordTooRecentlyChanged, thrown.ErrorCode);
    }

    // ── AccountManagement turns the ADSI ChangePassword COM error into a PasswordException ──
    // ── (dotnet/runtime SDSUtils.ChangePassword + ExceptionHelper.GetExceptionFromCOMException). ──
    // ── A wrong old password (0x80070056) is a credential failure, not a complexity failure.  ──

    [Fact]
    public void PasswordException_WithWrongPasswordInner_MapsToInvalidCredentials()
    {
        var ex = new PasswordException("The specified network password is not correct.",
            new COMException("wrong password", unchecked((int)0x80070056)));

        Assert.Equal(ApiErrorCode.InvalidCredentials, PasswordChangeProvider.ClassifyPasswordException(ex));
    }

    [Theory]
    [InlineData(unchecked((int)0x800708C5))] // NERR_PasswordTooShort (policy)
    [InlineData(unchecked((int)0x8007202F))] // constraint violation
    public void PasswordException_WithPolicyInner_StaysComplexPassword(int hresult)
    {
        var ex = new PasswordException("policy", new COMException("policy", hresult));

        Assert.Equal(ApiErrorCode.ComplexPassword, PasswordChangeProvider.ClassifyPasswordException(ex));
    }

    [Fact]
    public void PasswordException_WithoutInner_StaysComplexPassword()
    {
        Assert.Equal(ApiErrorCode.ComplexPassword,
            PasswordChangeProvider.ClassifyPasswordException(new PasswordException("policy")));
    }

    [Fact]
    public void MapUnauthorizedAccess_PermissionDenied_Rethrows()
    {
        var ex = new UnauthorizedAccessException("genuine permission failure")
        { HResult = unchecked((int)0x80070057) };

        Assert.Throws<UnauthorizedAccessException>(() =>
            PasswordChangeProvider.MapUnauthorizedAccess(ex));
    }
}
