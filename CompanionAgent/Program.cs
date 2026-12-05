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
    var httpClient = sp.GetRequiredService<HttpClient>();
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
