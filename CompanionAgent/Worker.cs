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
                // BanWatcher.BanRecord.BanDateUnix veio direto da coluna BanDate do
                // IPBan (IPAddresses) -- apesar do nome, NAO e Unix seconds: o IPBan
                // grava DateTime.Ticks (UTC) ali. FromUnixTimeSeconds nesse valor
                // sempre lancava ArgumentOutOfRangeException (achado ao vivo
                // 06/12/2026 na maquina do Bruno: heartbeat nunca reportava pq essa
                // excecao acontecia dentro do try antes do SendAsync, pra TODA ban
                // real do historico de producao).
                // Ticks fora do intervalo valido de DateTime (linha realmente corrompida)
                // nao pode travar o heartbeat inteiro pra sempre: pula so essa linha.
                var events = newBans
                    .Where(b => b.BanDateUnix >= DateTime.MinValue.Ticks && b.BanDateUnix <= DateTime.MaxValue.Ticks)
                    .Select(b => new BanEventDto(
                        b.IpAddress, "auto", new DateTimeOffset(new DateTime(b.BanDateUnix, DateTimeKind.Utc))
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
                    else
                    {
                        logger.LogWarning("comando de tipo desconhecido recebido: {Type} / {Ip}", command.Type, command.IpAddress);
                    }
                }

                // Se SendAsync ou ApplyBan/ApplyUnban falhar, o catch abaixo captura antes de
                // chegar aqui e o cursor não avança — os mesmos bans são reenviados no próximo
                // heartbeat. Seguro por design: ban_event (central-server) não tem constraint de
                // unicidade, então reenvio só cria linhas duplicadas, não corrompe estado.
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
                // Limitação conhecida da Fase 1: um 401/403 persistente (token revogado/errado)
                // cai aqui e fica tentando de novo a cada intervalo, pra sempre, sem escalonar —
                // não existe infra de alerta ainda. Aceito por agora; revisitar se causar
                // confusão real (ex: máquina "muda" sem ninguém notar).
                logger.LogError(ex, "falha no heartbeat — IPBan continua protegendo local independente disso");
            }

            await Task.Delay(TimeSpan.FromSeconds(intervalSeconds), stoppingToken);
        }
    }
}
