using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using PassReset.Common;
using PassReset.Web.Models;

namespace PassReset.Tests.Windows.Web.Controllers;

/// <summary>
/// Issue #113: operators can switch off the online HaveIBeenPwned check. With the check
/// off (or an offline corpus configured) the host makes zero requests to the HIBP range
/// API, the pre-check endpoint answers 404, and client settings tell the form to hide
/// the breach indicator. Every test swaps the "pwned" HttpClient's primary handler for a
/// counting fake so "zero requests" is observed, not assumed.
/// </summary>
public sealed class PwnedCheckSwitchTests
{
    private const string Prefix = "F3BBB";

    [Fact]
    public async Task SwitchedOff_FullChangeAndPreCheck_MakeZeroHibpRequests()
    {
        using var factory = new SwitchFactory(new() { ["PasswordChangeOptions:PwnedCheckEnabled"] = "false" });
        using var client = factory.CreateClient();
        var ct = TestContext.Current.CancellationToken;

        var change = await client.PostAsJsonAsync("/api/password", ValidChange(), ct);
        var preCheck = await client.PostAsJsonAsync("/api/password/pwned-check", new { prefix = Prefix }, ct);
        // The Windows adapter's submit-time check goes through this singleton; exercise it directly.
        var submitTime = await factory.Services.GetRequiredService<PwnedPasswordChecker>()
            .IsPwnedPasswordAsync("BrandNewP@ssword123");

        Assert.Equal(HttpStatusCode.OK, change.StatusCode);
        Assert.Equal(HttpStatusCode.NotFound, preCheck.StatusCode);
        Assert.False(submitTime);
        Assert.Equal(0, factory.Hibp.CallCount);
    }

    [Fact]
    public async Task OfflineCorpusConfigured_MakesZeroHibpRequests_EvenWithSwitchOn()
    {
        var corpus = Directory.CreateTempSubdirectory("hibp-");
        try
        {
            File.WriteAllText(Path.Combine(corpus.FullName, "00000.txt"), string.Empty);
            using var factory = new SwitchFactory(new()
            {
                ["PasswordChangeOptions:PwnedCheckEnabled"] = "true",
                ["PasswordChangeOptions:LocalPolicy:LocalPwnedPasswordsPath"] = corpus.FullName,
            });
            using var client = factory.CreateClient();
            var ct = TestContext.Current.CancellationToken;

            var change = await client.PostAsJsonAsync("/api/password", ValidChange(), ct);
            var preCheck = await client.PostAsJsonAsync("/api/password/pwned-check", new { prefix = Prefix }, ct);
            var submitTime = await factory.Services.GetRequiredService<PwnedPasswordChecker>()
                .IsPwnedPasswordAsync("BrandNewP@ssword123");

            Assert.Equal(HttpStatusCode.OK, change.StatusCode);
            Assert.Equal(HttpStatusCode.NotFound, preCheck.StatusCode);
            Assert.False(submitTime);
            Assert.Equal(0, factory.Hibp.CallCount);
            Assert.False(await ReadClientFlagAsync(client, ct));
        }
        finally
        {
            corpus.Delete(recursive: true);
        }
    }

    [Fact]
    public async Task SwitchedOff_ClientSettingsReportCheckDisabled()
    {
        using var factory = new SwitchFactory(new() { ["PasswordChangeOptions:PwnedCheckEnabled"] = "false" });
        using var client = factory.CreateClient();

        Assert.False(await ReadClientFlagAsync(client, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task OptionAbsent_DefaultBehaviourUnchanged()
    {
        using var factory = new SwitchFactory(new());
        using var client = factory.CreateClient();
        var ct = TestContext.Current.CancellationToken;

        var preCheck = await client.PostAsJsonAsync("/api/password/pwned-check", new { prefix = Prefix }, ct);

        Assert.Equal(HttpStatusCode.OK, preCheck.StatusCode);
        Assert.Equal(1, factory.Hibp.CallCount);
        Assert.True(await ReadClientFlagAsync(client, ct));
    }

    [Fact]
    public async Task ClientFlag_IsDerivedServerSide_NotConfigurableUnderClientSettings()
    {
        // The client's flag comes from PasswordChangeOptions only. A stray
        // ClientSettings:PwnedCheckEnabled must not be able to contradict it.
        using var factory = new SwitchFactory(new()
        {
            ["PasswordChangeOptions:PwnedCheckEnabled"] = "false",
            ["ClientSettings:PwnedCheckEnabled"] = "true",
        });
        using var client = factory.CreateClient();

        Assert.False(await ReadClientFlagAsync(client, TestContext.Current.CancellationToken));
    }

    private static ChangePasswordModel ValidChange() => new()
    {
        Username          = "anyuser",
        CurrentPassword   = "OldPassword1!",
        NewPassword       = "BrandNewP@ssword123",
        NewPasswordVerify = "BrandNewP@ssword123",
        Recaptcha         = string.Empty,
    };

    private static async Task<bool> ReadClientFlagAsync(HttpClient client, CancellationToken ct)
    {
        using var doc = JsonDocument.Parse(await client.GetStringAsync("/api/password", ct));
        return doc.RootElement.GetProperty("pwnedCheckEnabled").GetBoolean();
    }

    private sealed class CountingHibpHandler : HttpMessageHandler
    {
        private int _calls;
        public int CallCount => Volatile.Read(ref _calls);

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Interlocked.Increment(ref _calls);
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("") });
        }
    }

    private sealed class SwitchFactory(Dictionary<string, string?> overrides) : WebApplicationFactory<Program>
    {
        public CountingHibpHandler Hibp { get; } = new();

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Development");
            builder.ConfigureAppConfiguration((_, config) =>
            {
                var settings = new Dictionary<string, string?>
                {
                    ["WebSettings:UseDebugProvider"]               = "true",
                    ["WebSettings:EnableHttpsRedirect"]            = "false",
                    ["ClientSettings:MinimumDistance"]             = "0",
                    ["ClientSettings:Recaptcha:Enabled"]           = "false",
                    ["EmailNotificationSettings:Enabled"]          = "false",
                    ["PasswordExpiryNotificationSettings:Enabled"] = "false",
                    ["SiemSettings:Syslog:Enabled"]                = "false",
                    ["SiemSettings:AlertEmail:Enabled"]            = "false",
                    ["PasswordChangeOptions:PortalLockoutThreshold"] = "0",
                    ["PasswordChangeOptions:UseAutomaticContext"]  = "true",
                };
                foreach (var (k, v) in overrides) settings[k] = v;
                config.AddInMemoryCollection(settings);
            });
            builder.ConfigureTestServices(services =>
                services.AddHttpClient("pwned").ConfigurePrimaryHttpMessageHandler(() => Hibp));
        }
    }
}
