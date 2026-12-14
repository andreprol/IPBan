using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace CompanionAgent;

public class Worker(
    ILogger<Worker> logger,
    IConfiguration configuration,
    HeartbeatClient heartbeatClient,
    BanWatcher banWatcher,
    CommandApplier commandApplier,
    BlacklistApplier blacklistApplier
) : BackgroundService
{
    private long _cursor = 0;

    // Como serviço, LogError vai pro Event Log (Application). Com o central fora do
    // ar, logar toda falha (a cada 15-30s) inundaria o log da máquina da loja e
    // empurraria eventos reais pra fora. Loga a 1ª falha e depois 1 a cada
    // FailureLogEvery seguidas; a recuperação também é logada.
    private const int FailureLogEvery = 40;
    private int _consecutiveFailures = 0;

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

                var response = await heartbeatClient.SendAsync(events, blacklistApplier.AppliedVersion);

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

                // Lista negra permanente da loja, DEPOIS dos comandos: o central ja
                // marcou os comandos como entregues, uma falha aqui nao pode perde-los.
                // Try proprio: falha (arquivo travado, XML ilegivel, lista invalida) so
                // e logada; a versao nao avanca e a lista volta no proximo heartbeat.
                if (response.Blocklist is { } blocklist)
                {
                    ApplyBlocklist(blocklist);
                }

                // Se SendAsync ou ApplyBan/ApplyUnban falhar, o catch abaixo captura antes de
                // chegar aqui e o cursor não avança — os mesmos bans são reenviados no próximo
                // heartbeat. Seguro por design: ban_event (central-server) não tem constraint de
                // unicidade, então reenvio só cria linhas duplicadas, não corrompe estado.
                if (newBans.Count > 0)
                {
                    _cursor = newBans.Max(b => b.BanDateUnix);
                }

                if (_consecutiveFailures > 0)
                {
                    logger.LogWarning("heartbeat recuperado após {Falhas} falhas seguidas", _consecutiveFailures);
                    _consecutiveFailures = 0;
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
                _consecutiveFailures++;
                if (_consecutiveFailures == 1 || _consecutiveFailures % FailureLogEvery == 0)
                {
                    logger.LogError(ex,
                        "falha no heartbeat ({Falhas} seguidas) — IPBan continua protegendo local independente disso",
                        _consecutiveFailures);
                }
                else
                {
                    logger.LogDebug(ex, "falha no heartbeat ({Falhas} seguidas)", _consecutiveFailures);
                }
            }

            await Task.Delay(TimeSpan.FromSeconds(intervalSeconds), stoppingToken);
        }
    }

    private int _blocklistFailures = 0;

    private void ApplyBlocklist(BlocklistDto blocklist)
    {
        var shortVersion = blocklist.Version[..Math.Min(12, blocklist.Version.Length)];
        try
        {
            var changed = blacklistApplier.Apply(blocklist.Version, blocklist.Ips);
            logger.LogInformation(
                "lista negra da loja {Acao}: {Total} IPs (versao {Versao})",
                changed ? "aplicada" : "ja estava aplicada", blocklist.Ips.Count, shortVersion);
            _blocklistFailures = 0;
        }
        catch (Exception ex)
        {
            // Mesmo freio do heartbeat: nao inundar o Event Log a cada 30s.
            _blocklistFailures++;
            if (_blocklistFailures == 1 || _blocklistFailures % FailureLogEvery == 0)
            {
                logger.LogError(ex, "falha ao aplicar lista negra da loja (versao {Versao}, {Falhas} seguidas)",
                    shortVersion, _blocklistFailures);
            }
        }
    }
}
