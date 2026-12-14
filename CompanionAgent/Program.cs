using System.Net.Http;
using CompanionAgent;

// ContentRoot fixo na pasta do exe: rodando como Serviço do Windows o diretório
// atual é C:\Windows\System32, e o appsettings.json (com ApiToken/URL) não seria
// achado lá -- o agent subiria sem config e morreria no primeiro resolve.
var builder = Host.CreateApplicationBuilder(new HostApplicationBuilderSettings
{
    Args = args,
    ContentRootPath = AppContext.BaseDirectory,
});

// Serviço do Windows (pendência 5, 07/12/2026): antes rodava como processo solto
// e parava ao fechar a janela/logoff/reboot. Fora do SCM (console) isto é no-op,
// então rodar o exe direto pra debug continua funcionando igual.
builder.Services.AddWindowsService(options => options.ServiceName = "IPBanCompanion");

builder.Services.AddHttpClient<HeartbeatClient>((sp, client) =>
{
    var baseUrl = builder.Configuration["CompanionAgent:CentralServerBaseUrl"]
        ?? throw new InvalidOperationException("CompanionAgent:CentralServerBaseUrl não configurado");
    client.BaseAddress = new Uri(baseUrl);
    // Sem timeout explícito, uma conexão que morre em silêncio do lado do túnel
    // (Cloudflare) pode travar o SendAsync indefinidamente -- a thread do Worker
    // fica presa nesse await, nunca cai no catch, e o processo parece "vivo" no
    // Gerenciador de Tarefas mas nunca mais reporta heartbeat (achado ao vivo
    // 06/12/2026 na máquina do Bruno: heartbeat parou ~13min após o start).
    client.Timeout = TimeSpan.FromSeconds(30);
}).ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler
{
    // Reciclar a conexão periodicamente evita reusar um socket que o túnel já
    // derrubou do lado do servidor sem avisar o cliente.
    PooledConnectionLifetime = TimeSpan.FromMinutes(2),
});

builder.Services.AddSingleton(sp =>
{
    // AddHttpClient<HeartbeatClient>() acima registra um HttpClient NOMEADO
    // (nome = nameof(HeartbeatClient)) com BaseAddress configurado. Pegar
    // sp.GetRequiredService<HttpClient>() direto resolve um HttpClient SEM
    // nome, sem BaseAddress nenhum — bug real encontrado na revisão final:
    // toda chamada a SendAsync lançava InvalidOperationException ("BaseAddress
    // must be set"), o agent nunca conseguia reportar heartbeat de verdade.
    var httpClient = sp.GetRequiredService<IHttpClientFactory>().CreateClient(nameof(HeartbeatClient));
    // String vazia conta como ausente: o appsettings.json versionado vem com
    // "ApiToken": "" e "??" só pega null -- o agent subiria e tomaria 401 pra sempre.
    var apiToken = new[]
    {
        Environment.GetEnvironmentVariable("COMPANIONAGENT_APITOKEN"),
        builder.Configuration["CompanionAgent:ApiToken"],
    }.FirstOrDefault(t => !string.IsNullOrWhiteSpace(t))
        ?? throw new InvalidOperationException("ApiToken não configurado");
    return new HeartbeatClient(httpClient, apiToken);
});

builder.Services.AddSingleton(sp =>
{
    var path = builder.Configuration["CompanionAgent:IpBanSqlitePath"]
        ?? throw new InvalidOperationException("IpBanSqlitePath não configurado");
    return new BanWatcher(path);
});

builder.Services.AddSingleton(sp =>
{
    var dir = builder.Configuration["CompanionAgent:IpBanDirectory"]
        ?? throw new InvalidOperationException("IpBanDirectory não configurado");
    return new CommandApplier(dir);
});

builder.Services.AddSingleton(sp =>
{
    var dir = builder.Configuration["CompanionAgent:IpBanDirectory"]
        ?? throw new InvalidOperationException("IpBanDirectory não configurado");
    return new BlacklistApplier(dir);
});

builder.Services.AddHostedService<Worker>();

var host = builder.Build();
host.Run();
