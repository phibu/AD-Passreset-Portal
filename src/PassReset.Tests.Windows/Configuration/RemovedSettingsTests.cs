using System.Net;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using PassReset.Web.Configuration;

namespace PassReset.Tests.Windows.Configuration;

/// <summary>
/// Settings that were removed from PassReset must not break an existing configuration, and an
/// operator who still turns one on must be told at startup that it has no effect.
/// </summary>
public sealed class RemovedSettingsTests
{
    private static IConfiguration Config(params (string Key, string Value)[] values) =>
        new ConfigurationBuilder()
            .AddInMemoryCollection(values.ToDictionary(v => v.Key, v => (string?)v.Value))
            .Build();

    [Fact]
    public void AllowSetPasswordFallback_True_GivesARemovalWarning()
    {
        var warnings = RemovedSettings.Warnings(Config(("PasswordChangeOptions:AllowSetPasswordFallback", "true")));

        var warning = Assert.Single(warnings);
        Assert.Contains("AllowSetPasswordFallback", warning);
        Assert.Contains("removed", warning);
    }

    [Theory]
    [InlineData("false")]
    [InlineData(null)]
    public void AllowSetPasswordFallback_FalseOrAbsent_GivesNoWarning(string? value)
    {
        var config = value is null ? Config() : Config(("PasswordChangeOptions:AllowSetPasswordFallback", value));

        Assert.Empty(RemovedSettings.Warnings(config));
    }

    [Fact]
    public async Task Host_StartsWithTheRemovedKeyStillSet()
    {
        using var factory = new WebApplicationFactory<Program>().WithWebHostBuilder(b =>
        {
            b.UseEnvironment("Development");
            b.UseSetting("WebSettings:UseDebugProvider", "true");
            b.UseSetting("WebSettings:EnableHttpsRedirect", "false");
            b.UseSetting("PasswordChangeOptions:AllowSetPasswordFallback", "true");
        });
        using var client = factory.CreateClient();

        var response = await client.GetAsync("/api/password", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }
}
