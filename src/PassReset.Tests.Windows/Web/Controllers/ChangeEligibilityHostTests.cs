using System.DirectoryServices.Protocols;
using System.Net;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using PassReset.Common;
using PassReset.PasswordProvider.Ldap;
using PassReset.Tests.Fakes;
using PassReset.Web.Models;

namespace PassReset.Tests.Windows.Web.Controllers;

/// <summary>
/// Change Eligibility through the real host: a breached password is rejected before the
/// directory write. The host uses the directory adapter that runs without a domain controller;
/// its directory session and the HIBP range API are fakes.
/// </summary>
public sealed class ChangeEligibilityHostTests
{
    private const string BreachedPassword = "BrandNewP@ssword123";

    [Theory]
    [InlineData(false)]
    [InlineData(true)] // fail-open covers only an unreachable API, never a confirmed breach
    public async Task Host_BreachedPassword_IsRejectedBeforeTheDirectoryWrite(bool failOpen)
    {
        using var factory = new HostFactory(HibpBodyFor(BreachedPassword), failOpen);
        using var client = factory.CreateClient();

        var response = await client.PostAsJsonAsync("/api/password", Change(BreachedPassword),
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal(ApiErrorCode.PwnedPassword, await ReadFirstErrorAsync(response));
        Assert.Equal(0, factory.Session.ModifyCallCount);
    }

    [Fact]
    public async Task Host_PwnedCheckUnavailable_FailClosed_BlocksTheChange()
    {
        using var factory = new HostFactory(hibpBody: null, failOpen: false);
        using var client = factory.CreateClient();

        var response = await client.PostAsJsonAsync("/api/password", Change(BreachedPassword),
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal(ApiErrorCode.PwnedPasswordCheckFailed, await ReadFirstErrorAsync(response));
        Assert.Equal(0, factory.Session.ModifyCallCount);
    }

    private static ChangePasswordModel Change(string newPassword) => new()
    {
        Username          = "anyuser",
        CurrentPassword   = "OldPassword1!",
        NewPassword       = newPassword,
        NewPasswordVerify = newPassword,
        Recaptcha         = string.Empty,
    };

    /// <summary>A HIBP range body that lists the password's SHA-1 suffix as breached.</summary>
    private static string HibpBodyFor(string password)
    {
        var hash = Convert.ToHexString(SHA1.HashData(Encoding.UTF8.GetBytes(password)));
        return $"{hash[5..]}:42\r\n";
    }

    private static async Task<ApiErrorCode> ReadFirstErrorAsync(HttpResponseMessage response)
    {
        using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        return (ApiErrorCode)doc.RootElement.GetProperty("errors")[0].GetProperty("errorCode").GetInt32();
    }

    /// <summary>Returns <paramref name="body"/> for every range call, or 503 when it is null.</summary>
    private sealed class FixedHibpHandler(string? body) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct) =>
            Task.FromResult(body is null
                ? new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)
                : new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(body) });
    }

    private sealed class HostFactory(string? hibpBody, bool failOpen) : WebApplicationFactory<Program>
    {
        // The policy read fails to bind, so the policy is unknown and only the HIBP check decides.
        public FakeLdapSession Session { get; } = new() { BindThrows = new LdapException(81, "server down") };

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Development");
            // UseSetting, not ConfigureAppConfiguration: Program.cs reads WebSettings and
            // ProviderMode while it builds, before ConfigureAppConfiguration sources apply.
            foreach (var (key, value) in Settings())
                builder.UseSetting(key, value);
            builder.ConfigureTestServices(services =>
            {
                services.AddSingleton<Func<ILdapSession>>(_ => () => Session);
                services.AddHttpClient("pwned")
                    .ConfigurePrimaryHttpMessageHandler(() => new FixedHibpHandler(hibpBody));
            });
        }

        private Dictionary<string, string?> Settings() => new()
        {
            ["WebSettings:UseDebugProvider"]                 = "false",
            ["WebSettings:EnableHttpsRedirect"]              = "false",
            ["ClientSettings:MinimumDistance"]               = "0",
            ["ClientSettings:Recaptcha:Enabled"]             = "false",
            ["EmailNotificationSettings:Enabled"]            = "false",
            ["PasswordExpiryNotificationSettings:Enabled"]   = "false",
            ["SiemSettings:Syslog:Enabled"]                  = "false",
            ["SiemSettings:AlertEmail:Enabled"]              = "false",
            ["PasswordChangeOptions:PortalLockoutThreshold"] = "0",
            ["PasswordChangeOptions:ProviderMode"]           = "Ldap",
            ["PasswordChangeOptions:LdapHostnames:0"]        = "dc.example.test",
            ["PasswordChangeOptions:ServiceAccountDn"]       = "CN=svc,DC=example,DC=test",
            ["PasswordChangeOptions:ServiceAccountPassword"] = "not-a-secret",
            ["PasswordChangeOptions:BaseDn"]                 = "DC=example,DC=test",
            ["PasswordChangeOptions:FailOpenOnPwnedCheckUnavailable"] = failOpen ? "true" : "false",
        };
    }
}
