using CompanionAgent;

var builder = Host.CreateApplicationBuilder(args);

builder.Services.AddHttpClient<HeartbeatClient>((sp, client) =>
{
    var baseUrl = builder.Configuration["CompanionAgent:CentralServerBaseUrl"]
        ?? throw new InvalidOperationException("CompanionAgent:CentralServerBaseUrl não configurado");
    client.BaseAddress = new Uri(baseUrl);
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
    var apiToken = Environment.GetEnvironmentVariable("COMPANIONAGENT_APITOKEN")
        ?? builder.Configuration["CompanionAgent:ApiToken"]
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

builder.Services.AddHostedService<Worker>();

var host = builder.Build();
host.Run();
