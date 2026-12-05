using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace CompanionAgent;

public class Worker(
    ILogger<Worker> logger,
    IConfiguration configuration,
    HeartbeatClient heartbeatClient,
    BanWatcher banWatcher,
    CommandApplier commandApplier
) : BackgroundService
{
    private long _cursor = 0;

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var intervalSeconds = configuration.GetValue("CompanionAgent:HeartbeatIntervalSeconds", 30);

        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                var newBans = banWatcher.GetBansSince(_cursor);
                var events = newBans.Select(b => new BanEventDto(
                    b.IpAddress, "auto", DateTimeOffset.FromUnixTimeSeconds(b.BanDateUnix)
                ));

                var response = await heartbeatClient.SendAsync(events);

                foreach (var command in response.Commands)
                {
                    if (command.Type == "unban")
                    {
                        commandApplier.ApplyUnban(command.IpAddress);
                    }
                    else if (command.Type == "ban")
                    {
                        commandApplier.ApplyBan(command.IpAddress);
                    }
                }

                if (newBans.Count > 0)
                {
                    _cursor = newBans.Max(b => b.BanDateUnix);
                }

                logger.LogInformation(
                    "heartbeat ok: {BansReportados} bans reportados, {ComandosRecebidos} comandos recebidos",
                    newBans.Count, response.Commands.Count
                );
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "falha no heartbeat — IPBan continua protegendo local independente disso");
            }

            await Task.Delay(TimeSpan.FromSeconds(intervalSeconds), stoppingToken);
        }
    }
}
