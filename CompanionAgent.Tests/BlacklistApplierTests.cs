using System.Net;
using System.Text;
using System.Text.Json;
using System.Xml;
using CompanionAgent;
using Xunit;

namespace CompanionAgent.Tests;

public sealed class BlacklistApplierTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), $"companion-bl-{Guid.NewGuid()}");

    public BlacklistApplierTests() => Directory.CreateDirectory(_dir);

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    private string OverridePath => Path.Combine(_dir, BlacklistApplier.OverrideFileName);

    private string? ReadSetting(string key)
    {
        var doc = new XmlDocument();
        doc.Load(OverridePath);
        return (doc.SelectSingleNode($"/configuration/appSettings/add[@key='{key}']") as XmlElement)?.GetAttribute("value");
    }

    // Mesmo conteudo do template que vem com o IPBan.
    private const string IpBanTemplate = """
        <?xml version="1.0"?>
        <configuration>
          <LogFilesToParse><LogFiles></LogFiles></LogFilesToParse>
          <appSettings>
            <add key="BanTime" value="2.00:00:00" />
          </appSettings>
        </configuration>
        """;

    [Fact]
    public void Apply_GravaBlacklistPreservandoOutrasChaves()
    {
        File.WriteAllText(OverridePath, IpBanTemplate);
        var applier = new BlacklistApplier(_dir);

        var changed = applier.Apply("v1", ["1.1.1.1", "8.8.8.8"]);

        Assert.True(changed);
        Assert.Equal("1.1.1.1,8.8.8.8", ReadSetting("Blacklist"));
        Assert.Equal("2.00:00:00", ReadSetting("BanTime"));
        Assert.Equal("v1", applier.AppliedVersion);
    }

    [Fact]
    public void Apply_SubstituiListaAnteriorInteira()
    {
        var applier = new BlacklistApplier(_dir);
        applier.Apply("v1", ["1.1.1.1", "8.8.8.8"]);

        applier.Apply("v2", ["9.9.9.9"]);

        Assert.Equal("9.9.9.9", ReadSetting("Blacklist"));
        Assert.Equal("v2", applier.AppliedVersion);
    }

    [Fact]
    public void Apply_ListaVaziaLimpaBlacklist()
    {
        var applier = new BlacklistApplier(_dir);
        applier.Apply("v1", ["1.1.1.1"]);

        applier.Apply("v-vazia", []);

        Assert.Equal("", ReadSetting("Blacklist"));
    }

    [Fact]
    public void Apply_MesmoConteudoNaoReescreveArquivo()
    {
        var applier = new BlacklistApplier(_dir);
        applier.Apply("v1", ["1.1.1.1"]);
        var before = File.GetLastWriteTimeUtc(OverridePath);
        File.SetLastWriteTimeUtc(OverridePath, before.AddMinutes(-5));
        var stamp = File.GetLastWriteTimeUtc(OverridePath);

        // Servico reiniciou (versao em memoria perdida) e recebeu a mesma lista.
        var fresh = new BlacklistApplier(_dir);
        var changed = fresh.Apply("v1", ["1.1.1.1"]);

        Assert.False(changed);
        Assert.Equal(stamp, File.GetLastWriteTimeUtc(OverridePath));
        Assert.Equal("v1", fresh.AppliedVersion);
    }

    [Fact]
    public void Apply_SemArquivoCriaOverrideValido()
    {
        var applier = new BlacklistApplier(_dir);

        applier.Apply("v1", ["1.1.1.1"]);

        Assert.Equal("1.1.1.1", ReadSetting("Blacklist"));
    }

    [Fact]
    public void Apply_ArquivoIlegivelNaoESobrescrito()
    {
        // Ex.: lido no meio de um salvamento manual. Apagar o arquivo perderia a
        // Whitelist e as outras chaves do admin.
        const string broken = "<configuration><appSettings><add key=\"Whitelist\" value=\"1.2.3.4\" />";
        File.WriteAllText(OverridePath, broken);
        var applier = new BlacklistApplier(_dir);

        Assert.ThrowsAny<XmlException>(() => applier.Apply("v1", ["1.1.1.1"]));

        Assert.Equal(broken, File.ReadAllText(OverridePath));
        Assert.Null(applier.AppliedVersion);
    }

    [Theory]
    [InlineData("0.0.0.0/0")]
    [InlineData("192.168.0.10")]
    [InlineData("10.0.0.1")]
    [InlineData("user:admin")]
    [InlineData("1.1.1.1,2.2.2.2")]
    [InlineData("1")]
    public void Apply_ListaComItemInvalidoERecusadaInteira(string bad)
    {
        File.WriteAllText(OverridePath, IpBanTemplate);
        var before = File.ReadAllText(OverridePath);
        var applier = new BlacklistApplier(_dir);

        Assert.Throws<InvalidDataException>(() => applier.Apply("v1", ["8.8.8.8", bad]));

        Assert.Equal(before, File.ReadAllText(OverridePath));
        Assert.Null(applier.AppliedVersion);
    }

    [Fact]
    public void Apply_NaoDeixaArquivoTemporario()
    {
        new BlacklistApplier(_dir).Apply("v1", ["1.1.1.1"]);

        Assert.Empty(Directory.GetFiles(_dir, "*.tmp"));
    }
}

public class HeartbeatClientBlocklistTests
{
    private sealed class FakeHandler(string responseJson) : HttpMessageHandler
    {
        public string? LastRequestBody { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            LastRequestBody = request.Content is null ? null : await request.Content.ReadAsStringAsync(ct);
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(responseJson, Encoding.UTF8, "application/json"),
            };
        }
    }

    private static HeartbeatClient Client(FakeHandler handler) =>
        new(new HttpClient(handler) { BaseAddress = new Uri("http://central.test") }, "token");

    [Fact]
    public async Task SendAsync_MandaBlocklistVersionMesmoNulo()
    {
        var handler = new FakeHandler("""{"commands":[]}""");

        await Client(handler).SendAsync([], null);

        using var body = JsonDocument.Parse(handler.LastRequestBody!);
        Assert.True(body.RootElement.TryGetProperty("blocklist_version", out var v));
        Assert.Equal(JsonValueKind.Null, v.ValueKind);
        Assert.True(body.RootElement.TryGetProperty("events", out _));
    }

    [Fact]
    public async Task SendAsync_LeListaNegraDaResposta()
    {
        var handler = new FakeHandler("""{"commands":[],"blocklist":{"version":"abc","ips":["1.1.1.1"]}}""");

        var response = await Client(handler).SendAsync([], "old");

        Assert.NotNull(response.Blocklist);
        Assert.Equal("abc", response.Blocklist!.Version);
        Assert.Equal(["1.1.1.1"], response.Blocklist.Ips);
    }

    [Fact]
    public async Task SendAsync_SemListaNaResposta_BlocklistNulo()
    {
        var handler = new FakeHandler("""{"commands":[{"type":"ban","ip_address":"2.2.2.2"}]}""");

        var response = await Client(handler).SendAsync([], "abc");

        Assert.Null(response.Blocklist);
        Assert.Single(response.Commands);
    }
}

public class PublicIpValidatorTests
{
    [Theory]
    [InlineData("8.8.8.8")]
    [InlineData("45.33.1.2")]
    [InlineData("194.165.16.166")]
    [InlineData("2606:4700:4700::1111")]
    public void Aceita_IpPublico(string ip) => Assert.True(PublicIpValidator.IsPublicSingleIp(ip));

    [Theory]
    [InlineData("10.1.2.3")]
    [InlineData("172.16.5.5")]
    [InlineData("172.31.255.255")]
    [InlineData("192.168.1.1")]
    [InlineData("127.0.0.1")]
    [InlineData("169.254.1.1")]
    [InlineData("100.64.0.1")]
    [InlineData("203.0.113.7")]
    [InlineData("224.0.0.1")]
    [InlineData("255.255.255.255")]
    [InlineData("0.0.0.0")]
    [InlineData("::1")]
    [InlineData("fe80::1")]
    [InlineData("fd12::1")]
    [InlineData("::ffff:8.8.8.8")]
    [InlineData("1.2.3.0/24")]
    [InlineData(" 8.8.8.8")]
    [InlineData("1.2.3")]
    [InlineData("08.8.8.8")]
    [InlineData("")]
    [InlineData(null)]
    public void Recusa(string? ip) => Assert.False(PublicIpValidator.IsPublicSingleIp(ip));

    [Fact]
    public void Aceita_172_32_ForaDaFaixaPrivada() => Assert.True(PublicIpValidator.IsPublicSingleIp("172.32.0.1"));
}
