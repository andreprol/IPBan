<#
.SYNOPSIS
    Inventario, instalacao, status e desinstalacao do IPBan + CompanionAgent na
    frota, por maquina, por loja ou em todas as lojas, 100% em segundo plano.

.DESCRIPTION
    Roda no PC do Andre (nao na maquina alvo). Fala com a maquina pelo canal
    run_powershell do Delirio Manager (POST /api/machines/:id/run, X-Admin-Secret).
    Precisa rodar no terminal do Andre: o hook de seguranca bloqueia o Claude Code
    de ler .secrets\admin-secret.txt e chamar a API do Delirio Manager.

    Selecao de alvos (uma das tres):
      -Hostname <regex>   exatamente 1 maquina (padrao -Action Install, como antes)
      -Location <loja>    todas as maquinas daquela loja (nome ou key, sem acento ok)
      -All                todas as lojas
    Sempre excluidas: localidade que nao e uma das 10 lojas (Manutencao,
    Temporario, vazia...), mesmo se -Hostname bater. Loja comparada NORMALIZADA
    (trim, sem acento, minusculas). Offline -> lista "pendentes" no fim, sem erro.
    -BohFirst poe hostnames com "BOH" primeiro; -Max N limita o lote.
    Padrao de -Max: 3 em Install/Uninstall (cada maquina nova baixa ~76 MB de
    uma vez pelo link da loja, que e o mesmo do caixa/POS -- lote pequeno, de
    preferencia fora do horario); Inventory/Status/SetCentralUrl sem limite
    (so leitura ou comando pequeno).
    Com -Location/-All o -Action e obrigatorio.

    Acoes:
      Inventory  so leitura: firewall (perfis ligados), disco livre C:, RAM, Windows,
                 IPBan/RDPGuard presentes, RDP (ligado, porta real do registro, escutando),
                 IPv4 locais (cruzar com o NAT do pfSense), firewall de terceiro
                 (SecurityCenter2, ex.: Kaspersky). Grava
                 deploy\inventory-<data>.csv (gitignored) e lista quem NAO esta apto.
      Install    por maquina: (1) sonda se o Companion ja tem token; (2) sem token
                 (ou -Reenroll): cadastra no central (POST /api/sites/<key>/machines,
                 chave do tenant lida do Key Vault, nunca impressa) e entrega o
                 token num blob proprio da maquina (SAS leitura 2h) -- o token
                 NUNCA vai na linha de comando enviada a maquina (fica no historico
                 do Delirio); (3) a maquina cria C:\Windows\Temp\ipban-install-<guid>
                 (ACL so SYSTEM+Administradores, dono Administradores), baixa o
                 instalador + arquivos de entrada, confere o SHA256 do instalador e
                 registra uma tarefa SYSTEM one-shot que roda install-services.ps1.
                 O blob do token e apagado assim que a maquina confirma o download
                 (ou no fim da execucao, de qualquer jeito).
                 Cadastro feito e disparo sem "OK tarefa" (ou cadastro/blob que
                 falhou) -> maquina vai pros Pendentes com o motivo. Com -Reenroll
                 o token antigo ja foi invalidado no central: rodar de novo COM
                 -Reenroll (sem ele a sondagem ve token=true e nao entrega o novo).
      Status     com -Hostname: saida detalhada; em lote: 1 linha por maquina.
                 Mostra os valores do override imposto (UseDefaultBannedIPAddressHandler,
                 ProcessInternalIPAddresses) e marca ATENCAO se nao forem "false".
                 Tambem le do central (GET /api/sites/<key>/blocklist, chave do
                 tenant do Key Vault, nunca impressa) o ultimo heartbeat e se a
                 lista foi aplicada, casando externalId == id do Delirio;
                 heartbeat > 5 min = ATRASADO; ausente = "sem cadastro no central".
      Uninstall  dispara o instalador com -Action Uninstall (mesmo mecanismo).
      SetCentralUrl  troca CentralServerBaseUrl do Companion e reinicia o servico.
      FirewallOn liga os perfis do Firewall do Windows que estiverem desligados
                 (ActiveStore; padrao -Max 3) e cria ANTES a regra "IPBanSaaS-RedeInterna-Entrada"
                 (so nesses perfis):
                 libera entrada de 10/8, 172.16/12, 192.168/16, 169.254/16, fc00::/7,
                 fe80::/10 -- a rede interna (caixa, BOH, compartilhamento, impressora,
                 VPN entre lojas) continua passando como antes; so a entrada vinda da
                 internet passa a seguir as regras do Windows (e a lista do IPBan).
                 Guarda o estado original em C:\ProgramData\IPBanSaaS\firewall-before.json
                 (so na 1a vez). Nao mexe se algum perfil tiver saida padrao Block
                 (cortaria o agent), regra de saida Block ativa ou firewall de terceiro.
                 Depois de ligar testa TCP ao servidor do Delirio:443; sem saida, desfaz na hora
                 (loja que sai por proxy daria falso negativo: desfaz, lado seguro). Checagens
                 > 15s -> aborta antes de ligar (o canal mata o PowerShell aos 30s).
                 Idempotente: perfil ja ligado fica como esta.
      FirewallRollback  volta os perfis ao estado do firewall-before.json e remove a
                 regra se foi o FirewallOn que a criou.
      KasperskyProbe  so leitura: produtos Kaspersky do registro de desinstalacao (versao,
                 MSI ou setup, UninstallString/QuietUninstallString, NoRemove), servicos e
                 processos, agente de gerencia klnagent, se a autodefesa bloqueia ler
                 HKLM\...\KasperskyLab, antivirus registrado no Windows e estado do Defender.
                 Grava deploy\kaspersky-<data>.csv (gitignored). Base para a desinstalacao.
      KasperskyWscClean  remove da Central de Seguranca do Windows (root/SecurityCenter2,
                 FirewallProduct) o registro de firewall do Kaspersky cujo exe nao existe mais
                 (sobra que faz o FirewallOn recusar). Exe presente fica; processo Kaspersky rodando
                 = nada alterado. AntiVirusProduct nao e tocado (Defender). Registro do que saiu em
                 C:\ProgramData\IPBanSaaS\wsc-kaspersky-removido-<data>.json + reg export do Provider da WSC
                 (nao ha restauracao automatica). Rodar o FirewallOn em seguida: sem a entrada, o Windows
                 passa a avisar Firewall desligado.
      Rollout    UM comando por lote, em 4 etapas (chama este script por etapa):
                 1) Inventory; 2) KasperskyWscClean onde ha firewall orfao do Kaspersky;
                 3) FirewallOn onde ha perfil desligado -- o RDP publicado (so EC:
                 ec.delirio.com.br:<porta do registro>) e testado DESTE PC antes e depois;
                 respondia e parou -> FirewallRollback na hora naquela maquina;
                 4) Install -SkipInstalled (pula quem ja tem IPBan+Companion rodando;
                 fora: maquinas com RDPGuard e disco C: < 1 GB). Resumo no fim.
                 Maquina do EC com RDP que nao da pra verificar deste PC fica FORA do FirewallOn.
                 Ex.: -All -Action Rollout -ExcludeHostname 'BOH|^TERM'  ou  -Location gavea.
      Bans       so leitura, so -Hostname: IPs banidos pelo IPBan (regras IPBan_Block_*),
                 regras IPBan_* com contagem, ban.txt/unban.txt pendentes, auditoria de falha de
                 logon (auditpol) e linhas recentes do logfile.txt. Com -Ip: em qual regra o IP
                 esta, linhas do log com o IP, falhas 4625 (24h) e eventos RdpCoreTS 140 do IP,
                 e 4625 sem IP na ultima hora (NLA que nao registra origem).
                 Sem -Ip: os 5 IPs com mais falhas 4625 nas ultimas 24h.
      Unban      so -Hostname, -Ip obrigatorio: grava o IP no unban.txt do IPBan (mecanismo
                 do proprio IPBan) se ele estiver numa regra IPBan_Block_*, e espera ate ~20s
                 ele sair da regra. IP da lista da loja (GlobalBlacklist) NAO sai por aqui:
                 vem do Bloqueio de IPs do Delirio.
      RdpGuardProbe  so leitura: servico/versao do RDPGuard, arquivos das pastas dele
                 (tamanho, data, quantos IPv4 distintos cada arquivo de texto tem), regras de
                 firewall com "RdpGuard" (quantos enderecos), nomes de valores do registro.
                 Com -Ip: linhas dos logs do RDPGuard com o IP e falhas 4625 do IP nos
                 ultimos 30 dias agrupadas por conta/motivo/tipo de logon. Nada e alterado.
    -Ip <IPv4|IPv6>: alvo de Bans/Unban/RdpGuardProbe.
    -SkipInstalled (Install): nao reinstala quem ja tem token e servicos rodando.
    -ExcludeHostname <regex>: tira da selecao (ex.: 'BOH|^TERM' deixa Aloha de fora).

    -DryRun: lista alvos, exclusoes, loja de cada um e os passos, SEM rede alem do
    GET /api/machines (com -MachinesJsonPath, nem isso: le um JSON local).

    Pacotes: publish\ipban-svc.zip e publish\companionagent-svc.zip gerados por
    deploy\build-packages.ps1 (SHA256 calculado aqui, na hora do disparo).

    ASCII puro de proposito: PowerShell 5.1 le .ps1 sem BOM como ANSI.

.EXAMPLE
    .\dispatch-install-services.ps1 -All -Action Inventory
.EXAMPLE
    .\dispatch-install-services.ps1 -Hostname "^ASS-BOH$" -Action Install
.EXAMPLE
    .\dispatch-install-services.ps1 -Location "Gavea" -Action Status
.EXAMPLE
    .\dispatch-install-services.ps1 -Location tijuca -Action Install -BohFirst -Max 3 -DryRun
.EXAMPLE
    .\dispatch-install-services.ps1 -All -Action Install -DryRun -MachinesJsonPath .\test-machines-fixture.json
#>
[CmdletBinding(DefaultParameterSetName = "Hostname")]
param(
    [Parameter(Mandatory, ParameterSetName = "Hostname")][string]$Hostname,
    [Parameter(Mandatory, ParameterSetName = "Location")][string]$Location,
    [Parameter(Mandatory, ParameterSetName = "All")][switch]$All,
    [ValidateSet("Inventory", "Install", "Status", "Uninstall", "SetCentralUrl", "FirewallOn", "FirewallRollback", "KasperskyProbe", "KasperskyWscClean", "Rollout", "Bans", "Unban", "RdpGuardProbe")][string]$Action = "Install",
    # Bans/Unban/RdpGuardProbe: IP a procurar (Unban: obrigatorio). Validado e normalizado
    # antes de entrar no script remoto.
    [string]$Ip,
    # Regex: hostnames que saem da selecao (vale para qualquer acao)
    [string]$ExcludeHostname,
    [switch]$BohFirst,
    # Tamanho do lote. Padrao (sem -Max): 3 em Install/Uninstall (~76 MB por
    # maquina nova no link da loja, dividido com o POS), sem limite nas demais.
    [ValidateRange(1, 1000)][int]$Max,
    # Recadastra (gira o token) mesmo se o Companion ja tiver token funcionando
    [switch]$Reenroll,
    # Install: pula maquina com token + servicos IPBan e IPBanCompanion rodando (o Rollout usa).
    # Sem ele o Install reinstala/atualiza quem ja tem (e assim que se atualiza a versao).
    [switch]$SkipInstalled,
    # Filtro extra por id do Delirio (o Rollout usa com -All para repassar subconjuntos)
    [string[]]$MachineId,
    # Inventory: caminho exato do CSV (o Rollout passa, pra nao ler o CSV de outra execucao)
    [string]$InventoryOut,
    [switch]$DryRun,
    # So com -DryRun: resposta falsa de /api/machines (array JSON) pra testar offline
    [string]$MachinesJsonPath,
    # SetCentralUrl: novo CentralServerBaseUrl do appsettings.json do Companion
    [ValidatePattern('^https://[A-Za-z0-9.-]+$')][string]$CentralUrl,
    # Central do IPBan SaaS (cadastro + URL gravada no appsettings da maquina)
    [ValidatePattern('^https://[A-Za-z0-9.-]+$')][string]$CentralBaseUrl = "https://ipban.softwareinovations.com.br",
    # Pasta do CompanionAgent NA MAQUINA ALVO, quando ele nao esta rodando (sem
    # processo o instalador nao descobre sozinho). Bruno: C:\CompanionAgent.
    # Sem aspas/apostrofo/%/&/$/crase: o valor vai dentro do script remoto.
    [ValidatePattern('^[A-Za-z]:\\[^"''%&`$\r\n]*$')][string]$CompanionDir,
    # Padrao: ..\publish (resolvido no corpo: no PS 5.1 $PSScriptRoot vem vazio no param)
    [string]$PackageDir,
    [string]$ServidorURL = "https://dt-manager.brazilsouth.cloudapp.azure.com",
    [string]$StorageAccount = "dtmanagerdr",
    [string]$Container = "deploy",
    [string]$AdminSecretPath = "F:\RichClub\.secrets\admin-secret.txt",
    [string]$KeyVault = "kv-dt-manager",
    [string]$KeyVaultSecret = "IPBAN-SAAS-API-KEY",
    # Chamadas simultaneas ao run_powershell (Inventory/Status/sondagem). ~130
    # simultaneas ja deram 500 no servidor (05/11/2026).
    [ValidateRange(1, 10)][int]$Throttle = 5
)

$ErrorActionPreference = "Stop"
if (-not $PackageDir) { $PackageDir = Join-Path $PSScriptRoot "..\publish" }
$TaskName = "IPBanSaaS-InstallServices"

# Lojas = os 10 "name" de server/config/pfsenseStores.js do Delirio, ja
# NORMALIZADOS (trim, sem acento, minusculas) -- este arquivo e ASCII puro.
# Key da loja no Delirio == site_key no central.
$Stores = @(
    [pscustomobject]@{ Key = "assembleia";         Norm = "assembleia" }
    [pscustomobject]@{ Key = "citta";              Norm = "citta" }
    [pscustomobject]@{ Key = "barra_shopping";     Norm = "barra shopping" }
    [pscustomobject]@{ Key = "metropolitano";      Norm = "metropolitano" }
    [pscustomobject]@{ Key = "gavea";              Norm = "gavea" }
    [pscustomobject]@{ Key = "ipanema";            Norm = "ipanema" }
    [pscustomobject]@{ Key = "rio_sul";            Norm = "rio sul" }
    [pscustomobject]@{ Key = "tijuca";             Norm = "tijuca" }
    [pscustomobject]@{ Key = "escritorio_central"; Norm = "escritorio central" }
    [pscustomobject]@{ Key = "niteroi_plaza";      Norm = "niteroi plaza" }
)

# trim + NFD sem marcas combinantes (U+0300..U+036F) + minusculas
function ConvertTo-NormName([string]$s) {
    if ($null -eq $s) { return "" }
    $d = $s.Trim().Normalize([Text.NormalizationForm]::FormD)
    return ($d -replace '[\u0300-\u036f]', '').ToLowerInvariant()
}

function Get-StoreForLocation([string]$loc) {
    $n = ConvertTo-NormName $loc
    if (-not $n) { return $null }
    return ($Stores | Where-Object { $_.Norm -eq $n } | Select-Object -First 1)
}

function Write-Section([string]$t) { Write-Host ""; Write-Host "== $t ==" -ForegroundColor Cyan }

# ---------------------------------------------------------------------------
# 0. Parametros
if ($PSCmdlet.ParameterSetName -ne "Hostname" -and -not $PSBoundParameters.ContainsKey("Action")) {
    throw "com -Location/-All informe -Action explicitamente (Inventory, Install, Status, Uninstall, SetCentralUrl, FirewallOn, FirewallRollback, KasperskyProbe, KasperskyWscClean, Rollout, Bans, Unban, RdpGuardProbe)"
}
# -Ip: so endereco unico (sem CIDR/nome); o texto normalizado e o que vai pro script remoto.
if ($Ip) {
    $ipObj = $null
    $Ip = $Ip.Trim()
    # TryParse aceita "1.2.3" (vira 1.2.0.3) e le "010" como octal: IPv4 tem que voltar
    # identico do ToString(); IPv6 sem escopo (%12 nunca casaria nas regras/eventos)
    if ($Ip -match '[/\s%]' -or -not [Net.IPAddress]::TryParse($Ip, [ref]$ipObj) -or
        ($ipObj.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and $ipObj.ToString() -ne $Ip)) {
        throw "-Ip '$Ip' nao e um endereco IPv4/IPv6 unico"
    }
    $Ip = $ipObj.ToString()
    if ($Action -notin @("Bans", "Unban", "RdpGuardProbe")) { throw "-Ip so vale com -Action Bans, Unban ou RdpGuardProbe" }
}
if ($Action -in @("Bans", "Unban") -and $PSCmdlet.ParameterSetName -ne "Hostname") { throw "-Action $Action so com -Hostname (1 maquina)" }
if ($Action -eq "Unban" -and -not $Ip) { throw "-Ip obrigatorio com -Action Unban" }
if ($MachinesJsonPath -and -not $DryRun) { throw "-MachinesJsonPath so vale com -DryRun (ids falsos nunca vao pra API)" }
if ($Action -eq "SetCentralUrl" -and -not $CentralUrl) { throw "-CentralUrl obrigatorio com -Action SetCentralUrl" }
# Lote: -Max explicito vale sempre; sem ele, 3 em Install/Uninstall (download
# de ~76 MB por maquina no link da loja) e sem limite nas acoes leves.
if ($PSBoundParameters.ContainsKey("Max")) { $batchMax = $Max }
elseif ($Action -in @("Install", "Uninstall", "FirewallOn")) { $batchMax = 3 }
else { $batchMax = [int]::MaxValue }
# Barra final viraria \" na linha de comando da tarefa (-CompanionDir "C:\x\").
if ($CompanionDir) {
    # (checa antes: "C:" sem barra nao passaria no ValidatePattern do parametro)
    if ($CompanionDir -match '^[A-Za-z]:\\+$') { throw "-CompanionDir nao pode ser a raiz do disco" }
    $CompanionDir = $CompanionDir.TrimEnd('\')
}
$locationStore = $null
if ($PSCmdlet.ParameterSetName -eq "Location") {
    $n = ConvertTo-NormName $Location
    $locationStore = $Stores | Where-Object { $_.Norm -eq $n -or $_.Key -eq $n -or $_.Key -eq ($n -replace ' ', '_') } | Select-Object -First 1
    if (-not $locationStore) { throw "-Location '$Location' nao e uma loja. Lojas: $(($Stores | ForEach-Object { $_.Key }) -join ', ')" }
}

# --- Rollout --------------------------------------------------------------------
# Um comando por lote (pedido do Andre 15/12/2026: "uma a uma so termino ano que vem").
# Orquestra as acoes que ja existem, chamando este mesmo script por etapa:
#   1 Inventory (so leitura) -> deploy\inventory-<data>.csv
#   2 KasperskyWscClean nas que tem registro de firewall do Kaspersky
#   3 FirewallOn nas que tem perfil desligado; antes/depois testa DESTE PC o RDP
#     publicado (so EC publica RDP, decisao 15/12/2026); respondia antes e parou ->
#     FirewallRollback naquela maquina
#   4 Install -SkipInstalled (pula quem ja tem IPBan+Companion rodando); fora: RDPGuard
#     (trocar depois de validar) e disco C: < 1 GB
# Maquina que nao respondeu ao Inventory fica de fora de tudo (rodar de novo depois).
$RdpPublicHost = @{ escritorio_central = "ec.delirio.com.br" }
function Test-TcpPort([string]$h, [int]$port, [int]$ms = 3000) {
    $cl = New-Object Net.Sockets.TcpClient
    try {
        $iar = $cl.BeginConnect($h, $port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($ms)) { return $false }
        $cl.EndConnect($iar); return $true
    } catch { return $false } finally { $cl.Close() }
}
if ($Action -eq "Rollout") {
    if ($Reenroll) { throw "-Reenroll nao vale com Rollout (gira token de todo mundo); use -Action Install -Reenroll por maquina" }
    $base = @{ ServidorURL = $ServidorURL; StorageAccount = $StorageAccount; Container = $Container; AdminSecretPath = $AdminSecretPath
        KeyVault = $KeyVault; KeyVaultSecret = $KeyVaultSecret; Throttle = $Throttle; CentralBaseUrl = $CentralBaseUrl; PackageDir = $PackageDir }
    if ($CompanionDir) { $base.CompanionDir = $CompanionDir }
    # -ExcludeHostname vai pra TODA etapa (defesa extra alem do -MachineId)
    if ($ExcludeHostname) { $base.ExcludeHostname = $ExcludeHostname }
    $sel = @{}
    switch ($PSCmdlet.ParameterSetName) { "Hostname" { $sel.Hostname = $Hostname } "Location" { $sel.Location = $Location } "All" { $sel.All = $true } }
    if ($BohFirst) { $sel.BohFirst = $true }
    if ($PSBoundParameters.ContainsKey("Max")) { $sel.Max = $Max }
    if ($PSBoundParameters.ContainsKey("MachineId")) { $sel.MachineId = $MachineId }
    $stageOk = [ordered]@{}
    function Invoke-Stage([string]$title, [string]$act, [hashtable]$extra) {
        Write-Host ""
        Write-Host ("#" * 78) -ForegroundColor Magenta
        Write-Host "# ROLLOUT -- $title" -ForegroundColor Magenta
        Write-Host ("#" * 78) -ForegroundColor Magenta
        $a = $base.Clone()
        foreach ($k in $extra.Keys) { $a[$k] = $extra[$k] }
        $a.Action = $act
        $res = $true
        try { & $PSCommandPath @a } catch { Write-Host "etapa '$title' falhou: $($_.Exception.Message)" -ForegroundColor Red; $res = $false }
        $stageOk[$title] = $res
        return $res
    }
    function Get-Ids($rows) {
        $ids = @($rows | ForEach-Object { "$($_.Id)".Trim() } | Where-Object { $_ })
        $g = [guid]::Empty
        if (@($ids | Where-Object { -not [guid]::TryParse($_, [ref]$g) }).Count -or $ids.Count -ne @($rows).Count) { throw "Rollout: linha do inventario sem Id valido; nada mais foi feito" }
        return , $ids
    }
    if ($DryRun) {
        $a = $sel.Clone(); $a.DryRun = $true
        if ($MachinesJsonPath) { $a.MachinesJsonPath = $MachinesJsonPath }
        $null = Invoke-Stage "alvos (dry run do Inventory)" "Inventory" $a
        Write-Section "ROLLOUT -- etapas (DRY RUN, nada executado)"
        Write-Host "  1 Inventory (so leitura) nos alvos acima -> deploy\inventory-rollout-<data>.csv"
        Write-Host "  2 KasperskyWscClean nas que tiverem firewall do Kaspersky registrado na WSC"
        Write-Host "  3 FirewallOn nas com perfil desligado; RDP publicado ($(($RdpPublicHost.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')) testado deste PC"
        Write-Host "     antes (3 tentativas) e depois; nao verificavel (nao responde antes, porta invalida, ou este PC na LAN"
        Write-Host "     da loja) -> fica FORA do FirewallOn; respondia e parou -> FirewallRollback e reteste"
        Write-Host "  4 Install -SkipInstalled nas que responderam (fora: com RDPGuard, disco C: < 1 GB)"
        return
    }

    # 1 Inventario (CSV com nome proprio desta execucao)
    $invPath = Join-Path $PSScriptRoot ("inventory-rollout-{0}-{1}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"), $PID)
    $a1 = $sel.Clone(); $a1.InventoryOut = $invPath
    $null = Invoke-Stage "1/4 inventario (so leitura)" "Inventory" $a1
    if (-not (Test-Path -LiteralPath $invPath)) { throw "Rollout: o inventario nao gerou $invPath; nada mais foi feito" }
    $inv = @(Import-Csv -LiteralPath $invPath)
    $ok = @($inv | Where-Object { "$($_.Respondeu)" -eq "True" })
    $noResp = @($inv | Where-Object { "$($_.Respondeu)" -ne "True" })
    if ($ok.Count -eq 0) { Write-Host "Rollout: nenhuma maquina respondeu ao inventario; nada mais foi feito" -ForegroundColor Yellow; return }
    $null = Get-Ids $ok

    # 2 Kaspersky orfao
    $kav = @($ok | Where-Object { "$($_.FwTerceiro)" -match 'Kaspersky' })
    if ($kav.Count) { $null = Invoke-Stage "2/4 limpeza do firewall orfao do Kaspersky ($($kav.Count))" "KasperskyWscClean" @{ All = $true; MachineId = (Get-Ids $kav) } }
    else { Write-Section "ROLLOUT -- 2/4 limpeza Kaspersky: nenhuma maquina precisa" }

    # 3 Firewall + RDP
    $fwRows = @($ok | Where-Object { "$($_.FwDomain)" -eq "False" -or "$($_.FwPrivate)" -eq "False" -or "$($_.FwPublic)" -eq "False" })
    $rdpChk = @(); $rdpSkip = @(); $cut = @(); $fwGo = @()
    if ($fwRows.Count) {
        # Este PC na LAN de uma loja com RDP publicado: o teste passaria pela regra de rede
        # interna (NAT reflection) e daria "OK" falso -> nao verificavel.
        $myIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress })
        # Porta do registro so serve de porta publicada se for unica na loja e nao a 3389
        # padrao (NAT 456xx -> 3389, ou duas maquinas na mesma porta, cairia em outra maquina).
        $portCount = @{}
        foreach ($row in $ok) { if ($RdpPublicHost[$row.StoreKey] -and "$($row.RdpPort)" -match '^\d+$') { $k = "$($row.StoreKey):$($row.RdpPort)"; $portCount[$k] = 1 + [int]$portCount[$k] } }
        foreach ($row in $fwRows) {
            $h = $RdpPublicHost[$row.StoreKey]
            if (-not $h -or "$($row.RdpOn)" -eq "False") { $fwGo += $row; continue }
            $lanPrefixes = @(("$($row.IPv4)" -split ' ') | Where-Object { $_ -match '^(10|172|192\.168)\.' } | ForEach-Object { $_ -replace '\.\d+$', '.' })
            $why = $null
            if ("$($row.RdpOn)" -ne "True") { $why = "estado do RDP desconhecido ('$($row.RdpOn)')" }
            elseif ("$($row.RdpPort)" -notmatch '^\d+$') { $why = "porta RDP '$($row.RdpPort)' invalida" }
            elseif ("$($row.RdpPort)" -eq "3389") { $why = "porta 3389 padrao: porta publicada desconhecida" }
            elseif ($portCount["$($row.StoreKey):$($row.RdpPort)"] -gt 1) { $why = "porta $($row.RdpPort) repetida em outra maquina da loja" }
            elseif (@($myIps | Where-Object { $ip = $_; @($lanPrefixes | Where-Object { $ip.StartsWith($_) }).Count }).Count) { $why = "este PC esta na LAN da loja ($($lanPrefixes -join ',')*): teste daria OK falso" }
            else {
                $port = [int]$row.RdpPort; $antes = $false
                for ($i = 0; $i -lt 3 -and -not $antes; $i++) { $antes = Test-TcpPort $h $port; if (-not $antes) { Start-Sleep -Seconds 2 } }
                if (-not $antes) { $why = "$h`:$port nao respondia antes (3 tentativas)" }
                else { $rdpChk += [pscustomobject]@{ Id = $row.Id; Hostname = $row.Hostname; Host = $h; Port = $port; Depois = $null; Volta = $null } }
            }
            if ($why) { $rdpSkip += [pscustomobject]@{ Hostname = $row.Hostname; Why = $why } }
        }
        if ($rdpSkip.Count) {
            Write-Section "ROLLOUT -- FORA do FirewallOn: RDP publicado nao verificavel deste PC ($($rdpSkip.Count))"
            $rdpSkip | ForEach-Object { Write-Host ("  - {0}: {1}" -f $_.Hostname, $_.Why) -ForegroundColor Yellow }
        }
        # 3a: primeiro so as com RDP publicado, em lote proprio -> teste -> rollback na hora
        if ($rdpChk.Count) {
            $null = Invoke-Stage "3a/4 firewall do Windows -- com RDP publicado ($($rdpChk.Count))" "FirewallOn" @{ All = $true; MachineId = (Get-Ids $rdpChk); Max = 1000 }
            foreach ($x in $rdpChk) {
                $x.Depois = Test-TcpPort $x.Host $x.Port
                if (-not $x.Depois) { Start-Sleep -Seconds 3; $x.Depois = Test-TcpPort $x.Host $x.Port }
            }
            $cut = @($rdpChk | Where-Object { -not $_.Depois })
            if ($rdpChk.Count) {
                Write-Section "ROLLOUT -- RDP publicado, testado deste PC"
                $rdpChk | ForEach-Object { Write-Host ("  {0,-20} {1}:{2}  antes=True depois={3}" -f $_.Hostname, $_.Host, $_.Port, $_.Depois) -ForegroundColor $(if (-not $_.Depois) { "Red" } else { "Gray" }) }
            }
            if ($cut.Count) {
                Write-Host "RDP externo parou depois do FirewallOn em $(($cut | ForEach-Object { $_.Hostname }) -join ', '): desfazendo o firewall nelas" -ForegroundColor Red
                $null = Invoke-Stage "3a desfazer firewall onde o RDP parou ($($cut.Count))" "FirewallRollback" @{ All = $true; MachineId = (Get-Ids $cut); Max = 1000 }
                foreach ($x in $cut) {
                    $x.Volta = Test-TcpPort $x.Host $x.Port
                    if (-not $x.Volta) { Start-Sleep -Seconds 3; $x.Volta = Test-TcpPort $x.Host $x.Port }
                    if ($x.Volta) { Write-Host "  $($x.Hostname): RDP voltou depois do rollback" -ForegroundColor Green }
                    else { Write-Host "  $($x.Hostname): RDP CONTINUA FORA depois do rollback -- verificar ja" -ForegroundColor Red }
                }
            }
        }
        if ($fwGo.Count) { $null = Invoke-Stage "3b/4 firewall do Windows -- demais ($($fwGo.Count))" "FirewallOn" @{ All = $true; MachineId = (Get-Ids $fwGo); Max = 1000 } }
    } else { Write-Section "ROLLOUT -- 3/4 firewall: todos os perfis ja ligados" }

    # 4 IPBan
    $rg = @($ok | Where-Object { $_.RDPGuard -and "$($_.RDPGuard)" -ne "nao" })
    $lowDisk = @($ok | Where-Object { "$($_.Motivo)" -match 'disco C: < 1 GB' })
    $skipIds = @($rg + $lowDisk | ForEach-Object { $_.Id })
    $inst = @($ok | Where-Object { $skipIds -notcontains $_.Id })
    if ($inst.Count) { $null = Invoke-Stage "4/4 IPBan ($($inst.Count), pula quem ja tem)" "Install" @{ All = $true; MachineId = (Get-Ids $inst); Max = 1000; SkipInstalled = $true } }

    Write-Section "ROLLOUT -- resumo"
    Write-Host "  inventario: $invPath"
    Write-Host "  responderam: $($ok.Count) | Kaspersky: $($kav.Count) | FirewallOn tentado: $($fwGo.Count + $rdpChk.Count) | IPBan disparado/conferido: $($inst.Count)"
    foreach ($k in $stageOk.Keys) { if (-not $stageOk[$k]) { Write-Host "  ETAPA FALHOU: $k (ver acima)" -ForegroundColor Red } }
    if ($rdpSkip.Count) { Write-Host "  firewall NAO ligado (RDP nao verificavel): $(($rdpSkip | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    if ($cut.Count) {
        Write-Host "  RDP parou, firewall desfeito: $(($cut | ForEach-Object { "$($_.Hostname)[RDP $(if ($_.Volta) { 'voltou' } else { 'CONTINUA FORA' })]" }) -join ', ')" -ForegroundColor Red
    }
    Write-Host "  onde o FirewallOn recusou (ver Pendentes da etapa 3) ou nao rodou, o IPBan fica instalado mas so bloqueia quando o firewall for ligado" -ForegroundColor Yellow
    if ($rg.Count) { Write-Host "  com RDPGuard (IPBan NAO instalado; trocar depois): $(($rg | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    if ($lowDisk.Count) { Write-Host "  disco C: < 1 GB (IPBan NAO instalado): $(($lowDisk | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    if ($noResp.Count) { Write-Host "  nao responderam ao inventario (nada feito; rodar o Rollout de novo): $(($noResp | ForEach-Object { "$($_.Hostname) [$($_.Motivo)]" }) -join ', ')" -ForegroundColor Yellow }
    Write-Host "  a instalacao roda em segundo plano (~2 min por maquina); conferir com -Action Status na mesma selecao" -ForegroundColor Cyan
    return
}

# 1. Maquinas (UTF-8 explicito: a localidade tem acento)
if ($MachinesJsonPath) {
    $raw = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $MachinesJsonPath).Path, [Text.Encoding]::UTF8)
    Write-Host "maquinas lidas de $MachinesJsonPath (fixture, sem rede)" -ForegroundColor Yellow
} else {
    $wr = Invoke-WebRequest -Uri "$ServidorURL/api/machines" -UseBasicParsing -TimeoutSec 15
    $ms = New-Object IO.MemoryStream
    $wr.RawContentStream.Position = 0
    $wr.RawContentStream.CopyTo($ms)
    $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
}
$parsed = ConvertFrom-Json -InputObject $raw
if ($parsed -and $parsed.PSObject.Properties["machines"]) { $parsed = $parsed.machines }
$fleet = @($parsed | ForEach-Object {
    $st = Get-StoreForLocation ([string]$_.location)
    [pscustomobject]@{
        Id = [string]$_.id; Hostname = [string]$_.hostname; Location = [string]$_.location
        StoreKey = $(if ($st) { $st.Key } else { $null }); Status = [string]$_.status
    }
})

# 2. Selecao
switch ($PSCmdlet.ParameterSetName) {
    "Hostname" { $matched = @($fleet | Where-Object { $_.Hostname -match $Hostname }) }
    "Location" { $matched = @($fleet | Where-Object { $_.StoreKey -eq $locationStore.Key }) }
    "All"      { $matched = $fleet }
}
if ($PSBoundParameters.ContainsKey("MachineId")) {
    # Lista vazia/invalida NUNCA vira "sem filtro" (seria a frota inteira)
    $mids = @($MachineId | Where-Object { "$_".Trim() })
    $g = [guid]::Empty
    if ($mids.Count -eq 0 -or @($mids | Where-Object { -not [guid]::TryParse("$_", [ref]$g) }).Count) { throw "-MachineId vazio ou com id que nao e UUID; nada feito" }
    $matched = @($matched | Where-Object { $mids -contains $_.Id })
}
$excluded = @(); $eligible = @()
if ($ExcludeHostname) {
    foreach ($m in @($matched | Where-Object { $_.Hostname -match $ExcludeHostname })) {
        $excluded += [pscustomobject]@{ M = $m; Why = "-ExcludeHostname '$ExcludeHostname'" }
    }
    $matched = @($matched | Where-Object { $_.Hostname -notmatch $ExcludeHostname })
}
foreach ($m in $matched) {
    $g = [guid]::Empty
    if (-not $m.StoreKey) { $excluded += [pscustomobject]@{ M = $m; Why = "localidade '$($m.Location)' nao e loja" } }
    elseif (-not [guid]::TryParse($m.Id, [ref]$g)) { $excluded += [pscustomobject]@{ M = $m; Why = "id '$($m.Id)' nao e UUID" } }
    elseif (-not $m.Hostname) { $excluded += [pscustomobject]@{ M = $m; Why = "sem hostname" } }
    else { $eligible += $m }
}
if ($excluded.Count -gt 0) {
    Write-Section "Excluidas ($($excluded.Count))"
    $excluded | ForEach-Object { Write-Host ("  - {0} ({1}) [{2}]: {3}" -f $_.M.Hostname, $_.M.Location, $_.M.Id, $_.Why) -ForegroundColor DarkYellow }
}
if ($PSCmdlet.ParameterSetName -eq "Hostname" -and $eligible.Count -ne 1) {
    $eligible | ForEach-Object { Write-Host "  - $($_.Hostname) ($($_.Location)) $($_.Status)" }
    throw "-Hostname '$Hostname' bateu em $($eligible.Count) maquinas de loja; precisa ser exatamente 1"
}
$sortKeys = @(
    @{ Expression = { if ($BohFirst -and $_.Hostname -match "BOH") { 0 } else { 1 } } },
    @{ Expression = { $_.StoreKey } },
    @{ Expression = { $_.Hostname } }
)
$online = @($eligible | Where-Object { $_.Status -eq "online" } | Sort-Object $sortKeys)
$pending = New-Object System.Collections.ArrayList
foreach ($m in @($eligible | Where-Object { $_.Status -ne "online" } | Sort-Object $sortKeys)) {
    [void]$pending.Add([pscustomobject]@{ M = $m; Why = "status=$($m.Status)" })
}
$targets = @($online | Select-Object -First $batchMax)
$overflow = @($online | Select-Object -Skip $batchMax)

Write-Section "Alvos: $($targets.Count) (acao $Action)"
$targets | ForEach-Object { Write-Host ("  {0,-22} {1,-20} loja={2,-18} {3}" -f $_.Hostname, $_.Location, $_.StoreKey, $_.Id) }
if ($overflow.Count -gt 0) {
    $why = if ($PSBoundParameters.ContainsKey("Max")) { "-Max $batchMax" } else { "padrao $batchMax em $Action; use -Max para mudar" }
    Write-Host "fora do lote ($why) ($($overflow.Count)): $(($overflow | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow
}

function Show-Pending {
    if ($pending.Count -eq 0) { return }
    Write-Section "Pendentes ($($pending.Count)) -- rodar de novo conforme o motivo"
    $pending | ForEach-Object { Write-Host ("  - {0} ({1}) loja={2}: {3}" -f $_.M.Hostname, $_.M.Location, $_.M.StoreKey, $_.Why) -ForegroundColor Yellow }
}

# Regra criada pelo FirewallOn: libera entrada da rede interna (RFC1918, link-local, ULA)
$FwRuleName = "IPBanSaaS-RedeInterna-Entrada"
$FwInternal = @("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10")

# ---------------------------------------------------------------------------
# 3. Modo seco: so descreve
$pkgIpBan = Join-Path $PackageDir "ipban-svc.zip"
$pkgComp = Join-Path $PackageDir "companionagent-svc.zip"
$installer = Join-Path $PSScriptRoot "install-services.ps1"

if ($DryRun) {
    Write-Section "DRY RUN -- nada abaixo foi executado"
    $needFiles = switch ($Action) { "Install" { @($installer, $pkgIpBan, $pkgComp) } "Uninstall" { @($installer) } default { @() } }
    foreach ($f in $needFiles) {
        if (Test-Path -LiteralPath $f) { Write-Host ("  arquivo local OK: {0} sha256={1}" -f $f, (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash) }
        else { Write-Host "  FALTARIA arquivo local: $f (rode deploy\build-packages.ps1)" -ForegroundColor Red }
    }
    switch ($Action) {
        "Inventory" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell so leitura -> firewall, disco C:, RAM, Windows, IPBan, RDPGuard, porta 3389"
            Write-Host "  grava deploy\inventory-<data>.csv e lista quem NAO esta apto (firewall desligado, disco < 1 GB)"
        }
        "Status" {
            if ($PSCmdlet.ParameterSetName -eq "Hostname") { Write-Host "  run_powershell: saida detalhada (log do instalador, processos, servicos, lista negra, override imposto, regras)" }
            else { Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell -> 1 linha (RESULT, servicos, IPs na Blacklist, override imposto, regras GlobalBlacklist)" }
            $keys = @($targets | ForEach-Object { $_.StoreKey } | Sort-Object -Unique)
            Write-Host "  1x: le a chave do tenant do Key Vault $KeyVault/$KeyVaultSecret (nunca impressa)"
            Write-Host "  central: GET $CentralBaseUrl/api/sites/<key>/blocklist para $($keys.Count) loja(s): $($keys -join ', ')"
            Write-Host "     por maquina: ultimo heartbeat (ATRASADO se > 5 min) e lista aplicada, casando externalId == id do Delirio"
        }
        "SetCentralUrl" { Write-Host "  por alvo: run_powershell -> CentralServerBaseUrl=$CentralUrl no appsettings do Companion + restart do servico" }
        "KasperskyProbe" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell SO LEITURA -> Uninstall do registro (Kaspersky: versao, MSI/setup, desinstalador),"
            Write-Host "     servicos/processos, klnagent (agente de gerencia), leitura do registro KasperskyLab (autodefesa), antivirus do Windows, Defender"
            Write-Host "  grava deploy\kaspersky-<data>.csv (gitignored)"
        }
        "KasperskyWscClean" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell -> se avp/avpui/ksde/ksdeui rodando: nada alterado"
            Write-Host "     le root/SecurityCenter2 FirewallProduct com 'Kaspersky' (AntiVirusProduct nao); exe existe ou sem caminho -> mantem"
            Write-Host "     exe nao existe -> grava wsc-kaspersky-removido-<data>.json + reg export do Provider em C:\ProgramData\IPBanSaaS e Remove-CimInstance"
            Write-Host "     confere o que restou + firewall de terceiro (o mesmo teste do FirewallOn); depois rodar o FirewallOn"
        }
        "Bans" {
            Write-Host "  run_powershell SO LEITURA -> regras IPBan_* (IPs banidos em IPBan_Block_*), ban.txt/unban.txt, auditpol, logfile.txt"
            if ($Ip) { Write-Host "     com -Ip $Ip`: regra onde esta, linhas do log, 4625 (24h) e RdpCoreTS 140 do IP, 4625 sem IP (1h)" }
            else { Write-Host "     sem -Ip: 5 IPs com mais falhas 4625 nas ultimas 24h" }
        }
        "Unban" {
            Write-Host "  run_powershell -> se $Ip estiver numa regra IPBan_Block_*: grava em <pasta do IPBan>\unban.txt e espera ate ~20s sair da regra"
            Write-Host "     IP na GlobalBlacklist (lista da loja) NAO sai por aqui; nao banido -> nada gravado"
        }
        "RdpGuardProbe" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell SO LEITURA -> servico/versao RDPGuard, arquivos das pastas (IPv4 distintos por arquivo),"
            Write-Host "     regras de firewall 'RdpGuard', nomes de valores do registro"
            if ($Ip) { Write-Host "     com -Ip $Ip`: linhas dos logs do RDPGuard e 4625 dos ultimos 30 dias agrupadas por conta/motivo/tipo" }
        }
        "FirewallOn" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell ->"
            Write-Host "     1) le os perfis (ActiveStore); todos ligados -> nada a fazer"
            Write-Host "     2) aborta sem mexer se: saida padrao Block, regra de SAIDA Block ativa, firewall de terceiro"
            Write-Host "     3) grava C:\ProgramData\IPBanSaaS\firewall-before.json (so se nao houver um valido; pasta SYSTEM+Administradores)"
            Write-Host "     4) cria/ajusta regra $FwRuleName so nos perfis desligados (entrada Allow de $($FwInternal -join ', '))"
            Write-Host "     5) liga os perfis desligados; testa TCP $(([Uri]$ServidorURL).Host):443 -- falhou -> desfaz na hora"
            Write-Host "     padrao -Max 3 (canario); use -Max para lote maior"
        }
        "FirewallRollback" {
            Write-Host "  por alvo (ate $Throttle em paralelo): run_powershell -> desliga os perfis que estavam desligados no firewall-before.json,"
            Write-Host "     remove $FwRuleName se foi criada pelo FirewallOn, renomeia o json para firewall-before.restored-<data>.json"
        }
        "Uninstall" {
            Write-Host "  1x: sobe install-services.ps1 pro Blob $StorageAccount/$Container (SAS leitura 2h)"
            Write-Host "  por alvo: run_powershell -> pasta C:\Windows\Temp\ipban-install-<guid> (SYSTEM+Administradores), baixa o instalador, confere SHA256, tarefa SYSTEM '$TaskName' com -Action Uninstall"
        }
        "Install" {
            Write-Host "  1x: le a chave do tenant do Key Vault $KeyVault/$KeyVaultSecret (so se algum alvo precisar de cadastro; nunca impressa)"
            Write-Host "  1x: sobe install-services.ps1, ipban-svc.zip e companionagent-svc.zip pro Blob $StorageAccount/$Container (SAS leitura 2h)"
            Write-Host "  sondagem (ate $Throttle em paralelo): Companion ja tem token? tarefa anterior rodando?"
            if ($CompanionDir) { Write-Host "  -CompanionDir na maquina alvo: $CompanionDir" }
            foreach ($t in $targets) {
                Write-Host ("  [{0}] loja={1}:" -f $t.Hostname, $t.StoreKey) -ForegroundColor White
                $enrollWhy = if ($Reenroll) { "sempre (-Reenroll, gira o token)" } else { "so se a sondagem disser que nao ha token" }
                Write-Host ("     a) cadastro: POST {0}/api/sites/{1}/machines {{externalId={2}, hostname={3}}} -- {4}" -f $CentralBaseUrl, $t.StoreKey, $t.Id, $t.Hostname, $enrollWhy)
                Write-Host  "     b) token -> blob ipban-enroll-<guid>.json (SAS leitura 2h), nunca no comando"
                Write-Host  "     c) run_powershell: pasta C:\Windows\Temp\ipban-install-<guid> (SYSTEM+Administradores, dono Administradores), baixa instalador + URLs dos zips + cadastro, confere SHA256, tarefa SYSTEM '$TaskName'"
                Write-Host  "     d) apaga o blob do cadastro assim que a maquina confirma o download (ou no fim)"
                Write-Host  "     e) cadastro/blob falhou ou disparo sem 'OK tarefa' -> Pendentes com o motivo"
            }
        }
    }
    Show-Pending
    return
}

# ---------------------------------------------------------------------------
# 4. Execucao real
if ($targets.Count -eq 0) { Write-Host "nenhum alvo online" -ForegroundColor Yellow; Show-Pending; return }

# Arquivo tem cabecalho ("adminSecret" + linha de "----") antes do valor: mesma
# leitura dos scripts do Delirio Manager (deploy/push-agent-to-machines.ps1).
$adminSecret = (Get-Content $AdminSecretPath | Where-Object { $_ -and $_ -notmatch '^-+$' -and $_ -ne 'adminSecret' } | Select-Object -First 1).Trim()

# Roda $script em cada maquina (ate $throttle simultaneas). Devolve id ->
# { Output; Error; NoResponse }. Base64 evita problema de aspas/$ no JSON -> agent
# -> powershell -Command. O canal mata o PowerShell remoto em 30s.
function Invoke-RemoteMany($list, [string]$remoteScript, [int]$throttle) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($remoteScript))
    $cmd = '$b="{0}";$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b));Invoke-Expression $s' -f $b64
    $body = @{ script = $cmd } | ConvertTo-Json -Compress
    $results = @{}
    $queue = New-Object System.Collections.Queue
    foreach ($x in @($list)) { $queue.Enqueue($x) }
    $running = @()
    while ($queue.Count -gt 0 -or $running.Count -gt 0) {
        while ($queue.Count -gt 0 -and $running.Count -lt $throttle) {
            $m = $queue.Dequeue()
            $job = Start-Job -ScriptBlock {
                param($uri, $secret, $body)
                try {
                    Invoke-RestMethod -Uri $uri -Method Post -Headers @{ "X-Admin-Secret" = $secret } `
                        -ContentType "application/json" -Body $body -TimeoutSec 60
                } catch {
                    $code = $null
                    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
                    [pscustomobject]@{ success = $false; output = $null; httpError = $code; detail = "$($_.ErrorDetails.Message)"; message = $_.Exception.Message }
                }
            } -ArgumentList "$ServidorURL/api/machines/$($m.Id)/run", $adminSecret, $body
            $running += [pscustomobject]@{ Job = $job; M = $m; Start = Get-Date }
        }
        $still = @()
        foreach ($r in $running) {
            if ($r.Job.State -notin @("Running", "NotStarted")) {
                $resp = $null
                try { $resp = Receive-Job $r.Job -ErrorAction Stop | Select-Object -Last 1 } catch { $resp = [pscustomobject]@{ success = $false; message = $_.Exception.Message } }
                Remove-Job $r.Job -Force
                $res = [pscustomobject]@{ Output = $null; Error = $null; NoResponse = $false }
                if ($resp -and $resp.PSObject.Properties["httpError"]) {
                    if ($resp.httpError -eq 504) { $res.NoResponse = $true; $res.Error = "servidor nao recebeu resposta da maquina em 35s" }
                    else {
                        $res.Error = "HTTP $($resp.httpError) $($resp.message)"
                        try { $det = $resp.detail | ConvertFrom-Json; if ($det.output) { $res.Output = [string]$det.output } } catch { }
                    }
                } elseif ($resp) { $res.Output = [string]$resp.output }
                else { $res.Error = "resposta vazia" }
                $results[$r.M.Id] = $res
            } elseif (((Get-Date) - $r.Start).TotalSeconds -gt 45) {
                Stop-Job $r.Job; Remove-Job $r.Job -Force
                $results[$r.M.Id] = [pscustomobject]@{ Output = $null; Error = "sem resposta em 45s (nao e necessariamente falha)"; NoResponse = $true }
            } else { $still += $r }
        }
        $running = $still
        if ($running.Count -gt 0) { Start-Sleep -Milliseconds 300 }
    }
    return $results
}

# Linha "<TAG> {json}" da saida remota -> objeto (ou $null)
function Get-TaggedJson([string]$output, [string]$tag) {
    if (-not $output) { return $null }
    $line = @($output -split "`r?`n" | Where-Object { $_.StartsWith("$tag ") }) | Select-Object -Last 1
    if (-not $line) { return $null }
    try { return ($line.Substring($tag.Length + 1) | ConvertFrom-Json) } catch { return $null }
}

function Write-DecisionLog([string]$what) {
    $hosts = ($targets | ForEach-Object { $_.Hostname }) -join ","
    if ($hosts.Length -gt 300) { $hosts = $hosts.Substring(0, 300) + "..." }
    $logLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm')] MEDIUM | dispatch-install-services.ps1 -Action $Action ($($targets.Count) maquinas: $hosts) | razao: $what"
    Add-Content -Path (Join-Path $PSScriptRoot "..\.claude\decision.log") -Value $logLine
}

# Chave do tenant do Key Vault (so em variavel; nunca impressa nem gravada).
function Get-TenantKey {
    $k = az keyvault secret show --vault-name $KeyVault --name $KeyVaultSecret --query value -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $k) { throw "nao consegui ler $KeyVaultSecret do Key Vault $KeyVault (rode 'az login')" }
    $k = "$k".Trim()
    if ($k -notmatch '^ipbt_') { throw "valor de $KeyVaultSecret fora do formato esperado (ipbt_...)" }
    return $k
}

# Visao do central por loja: GET /api/sites/<key>/blocklist. Devolve
# @{ Err = "..." } se nao deu pra ler, ou @{ ByExt = @{ externalId -> maquina } }
# por loja. Nunca lanca (Status continua sem a coluna do central).
function Get-CentralView([string[]]$storeKeys) {
    $view = @{}
    $key = $null
    try { $key = Get-TenantKey }
    catch {
        foreach ($sk in $storeKeys) { $view[$sk] = @{ Err = "central nao consultado: $($_.Exception.Message)" } }
        return $view
    }
    try {
        foreach ($sk in $storeKeys) {
            try {
                $b = Invoke-RestMethod -Method Get -Uri "$CentralBaseUrl/api/sites/$sk/blocklist" `
                    -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 20
                $by = @{}
                foreach ($cm in @($b.machines)) { if ($cm -and $cm.externalId) { $by[([string]$cm.externalId).ToLowerInvariant()] = $cm } }
                $view[$sk] = @{ ByExt = $by }
            } catch {
                $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { "sem resposta" }
                $view[$sk] = @{ Err = "central HTTP $code" }
            }
        }
    } finally { $key = $null }
    return $view
}

# Texto da coluna "Central" de uma maquina. ATRASADO: heartbeat > 5 min (ou nunca).
function Format-CentralState($view, $m) {
    $v = $view[$m.StoreKey]
    if (-not $v) { return "central nao consultado" }
    if ($v.Err) { return $v.Err }
    $cm = $v.ByExt[$m.Id.ToLowerInvariant()]
    if (-not $cm) { return "sem cadastro no central" }
    $hb = $cm.lastHeartbeatAt
    $ap = if ($cm.applied -eq $true) { "sim" } else { "nao" }
    if (-not $hb) { return "heartbeat nunca ATRASADO | lista aplicada=$ap" }
    # PS 7 ja converte data ISO em DateTime; PS 5.1 deixa string
    if ($hb -is [datetime]) { $hbUtc = $hb.ToUniversalTime() }
    else { $hbUtc = [DateTimeOffset]::Parse([string]$hb, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime }
    $age = (Get-Date).ToUniversalTime() - $hbUtc
    $ageTxt = if ($age.TotalMinutes -lt 1) { "{0:N0}s" -f [Math]::Max(0, $age.TotalSeconds) } elseif ($age.TotalHours -lt 2) { "{0:N0} min" -f $age.TotalMinutes } else { "{0:N1} h" -f $age.TotalHours }
    $late = if ($age.TotalMinutes -gt 5) { " ATRASADO" } else { "" }
    return "heartbeat ha $ageTxt$late | lista aplicada=$ap"
}

# --- SetCentralUrl ---------------------------------------------------------
if ($Action -eq "SetCentralUrl") {
    $remote = (@'
try {
    $svc = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'"
    if (-not $svc) { throw "servico IPBanCompanion nao existe" }
    $dir = Split-Path ($svc.PathName -replace '^"([^"]+)".*$', '$1')
    $cfg = Join-Path $dir "appsettings.json"
    Copy-Item $cfg "$cfg.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    $j = Get-Content $cfg -Raw | ConvertFrom-Json
    $old = $j.CompanionAgent.CentralServerBaseUrl
    $j.CompanionAgent.CentralServerBaseUrl = "__URL__"
    $j | ConvertTo-Json -Depth 5 | Set-Content $cfg -Encoding UTF8
    Restart-Service IPBanCompanion -Force
    $s = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'"
    "OK central: $old -> __URL__ | IPBanCompanion {0} PID {1}" -f $s.State, $s.ProcessId
} catch { "ERRO: $($_.Exception.Message)" }
'@).Replace("__URL__", $CentralUrl)
    foreach ($t in $targets) {
        $r = (Invoke-RemoteMany @($t) $remote 1)[$t.Id]
        Write-Host "[$($t.Hostname)] $($r.Output) $($r.Error)"
        if ($r.NoResponse) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = $r.Error }) }
    }
    Write-DecisionLog "troca CentralServerBaseUrl do Companion para $CentralUrl"
    Show-Pending
    return
}

# Firewall de terceiro (Central de Seguranca do Windows). Trecho UNICO, colado nos scripts
# remotos do FirewallOn e do Inventory (__FW3P__) para os dois decidirem igual.
# Filtro ancorado: so o firewall nativo sai; "Kaspersky Endpoint Security for Windows" fica.
# Estado [on|off] = nibble do firewall em productState (0x..1...). Falha na consulta (ex.:
# Windows Server sem SecurityCenter2, WMI quebrado) vira $fw3pErr, nunca "nao tem".
$Fw3pSnippet = @'
$fw3p = @(); $fw3pErr = $null
try {
    $fw3p = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName FirewallProduct -OperationTimeoutSec 5 -ErrorAction Stop |
        Where-Object { "$($_.displayName)" -notmatch '^(Windows|Microsoft)( Defender)? Firewall$' } |
        ForEach-Object { "{0}[{1}]" -f $_.displayName, $(if ((([int64]$_.productState -shr 12) -band 0xF) -eq 1) { "on" } else { "off" }) } |
        Select-Object -Unique)
} catch { $fw3pErr = "$($_.Exception.Message)".Trim() }
'@

# --- FirewallOn / FirewallRollback -----------------------------------------
if ($Action -in @("FirewallOn", "FirewallRollback")) {
    $fwOn = @'
$o = [ordered]@{ ok = $false }
$sw = [Diagnostics.Stopwatch]::StartNew()
try {
    $ErrorActionPreference = "Stop"
    $rule = "__RULE__"
    $dir = Join-Path $env:ProgramData "IPBanSaaS"
    $state = Join-Path $dir "firewall-before.json"
    $act = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    $before = [ordered]@{}
    foreach ($p in $act) { $before[[string]$p.Name] = ("$($p.Enabled)" -eq "True") }
    $o.before = $before
    $off = @(foreach ($k in @($before.Keys)) { if (-not $before[$k]) { $k } })
    if ($off.Count -eq 0) { $o.rule = "-"; $o.changed = ""; $o.after = $before; $o.ok = $true; throw "__NADA__" }
    # Pre-checks (nada alterado se falhar): ligar nao pode cortar a saida do agent
    $blockOut = @($act | Where-Object { "$($_.DefaultOutboundAction)" -eq "Block" } | ForEach-Object { [string]$_.Name })
    if ($blockOut.Count -gt 0) { throw "saida padrao Block em $($blockOut -join ','): ligar cortaria o agent; nada alterado" }
    $outRules = @(Get-NetFirewallRule -Direction Outbound -Action Block -Enabled True -PolicyStore ActiveStore -ErrorAction SilentlyContinue)
    if ($outRules.Count -gt 0) { throw "$($outRules.Count) regra(s) de SAIDA Block ativas ($((@($outRules | Select-Object -First 3 | ForEach-Object { $_.DisplayName })) -join '; ')): passariam a valer; nada alterado" }
__FW3P__
    if ($fw3pErr) { throw "nao consegui checar firewall de terceiro ($fw3pErr); nada alterado" }
    # Qualquer produto registrado aborta, ligado ou nao (lado seguro; o estado so informa)
    if ($fw3p.Count -gt 0) { throw "firewall de terceiro ($($fw3p -join '; ')): nao ligar o do Windows junto; nada alterado" }
    # Estado original: so na 1a vez, escrita atomica, pasta so SYSTEM+Administradores
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    & icacls.exe $dir /inheritance:r /grant "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" | Out-Null
    $had = @(Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue).Count -gt 0
    $valid = $false
    $wroteState = $false
    if (Test-Path -LiteralPath $state) { try { $valid = [bool](Get-Content -LiteralPath $state -Raw | ConvertFrom-Json).profiles } catch { } }
    # O canal mata o PowerShell aos 30s: ligar + testar + desfazer precisa caber no que sobra
    if ($sw.Elapsed.TotalSeconds -gt 15) { throw ("checagens levaram {0:N0}s (limite 15s antes de ligar); nada alterado" -f $sw.Elapsed.TotalSeconds) }
    if (-not $valid) {
        $wroteState = $true
        $tmp = "$state.tmp"
        [ordered]@{ profiles = $before; ruleCreatedByUs = (-not $had); at = (Get-Date).ToString("o") } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath $tmp -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $state -Force
    }
    # Regra Allow da rede interna SO nos perfis que estavam desligados (nao afrouxa perfil ja ligado)
    $prof = $off -join ","
    $curProf = $null
    if ($had) {
        # Uniao com o escopo atual: nunca tira o Allow de um perfil que uma execucao anterior ja ligou
        $curProf = [string](Get-NetFirewallRule -Name $rule).Profile
        $newProf = if ($curProf -match "Any") { "Any" } else { ((@($curProf -split ",\s*") + $off) | Where-Object { $_ } | Sort-Object -Unique) -join "," }
        Set-NetFirewallRule -Name $rule -Profile $newProf -Enabled True
        $o.rule = "ja existia (perfis $newProf)"
    }
    else {
        New-NetFirewallRule -Name $rule -DisplayName "IPBanSaaS - libera entrada da rede interna" `
            -Direction Inbound -Action Allow -Profile $prof -RemoteAddress @(__NETS__) | Out-Null
        $o.rule = "criada (perfis $prof)"
    }
    Set-NetFirewallProfile -Profile $off -Enabled True
    $o.changed = $prof
    # Conferencia de saida: TCP ao servidor do agent; falhou -> desfaz na hora
    $c = New-Object Net.Sockets.TcpClient
    $okNet = $false
    try { $okNet = $c.ConnectAsync("__HOST__", 443).Wait(6000) -and $c.Connected } catch { } finally { $c.Close() }
    if (-not $okNet) {
        Set-NetFirewallProfile -Profile $off -Enabled False
        if ($had) { Set-NetFirewallRule -Name $rule -Profile $curProf -ErrorAction SilentlyContinue }
        else { Remove-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue }
        if ($wroteState) { Remove-Item -LiteralPath $state -Force -ErrorAction SilentlyContinue }
        throw "sem saida TCP para __HOST__:443 depois de ligar; DESFEITO (perfis $prof desligados de novo)"
    }
    $after = [ordered]@{}
    foreach ($p in @(Get-NetFirewallProfile -PolicyStore ActiveStore)) { $after[[string]$p.Name] = ("$($p.Enabled)" -eq "True") }
    $o.after = $after
    $still = @(foreach ($k in @($after.Keys)) { if (-not $after[$k]) { $k } })
    if ($still.Count -gt 0) { $o.error = "continua desligado no ActiveStore: $($still -join ',') (GPO?)" } else { $o.ok = $true }
} catch { if ($_.Exception.Message -ne "__NADA__") { $o.ok = $false; $o.error = $_.Exception.Message } }
"FW " + ($o | ConvertTo-Json -Compress -Depth 3)
'@
    $fwBack = @'
$o = [ordered]@{ ok = $false }
try {
    $ErrorActionPreference = "Stop"
    $rule = "__RULE__"
    $state = Join-Path $env:ProgramData "IPBanSaaS\firewall-before.json"
    if (-not (Test-Path -LiteralPath $state)) { throw "sem firewall-before.json: FirewallOn nunca rodou aqui; nada alterado" }
    $s = Get-Content -LiteralPath $state -Raw | ConvertFrom-Json
    $o.before = $s.profiles
    $restore = @(foreach ($n in "Domain", "Private", "Public") { if ($s.profiles.$n -eq $false) { $n } })
    if ($restore.Count -gt 0) { Set-NetFirewallProfile -Profile $restore -Enabled False }
    $o.changed = ($restore -join ",")
    if ($s.ruleCreatedByUs -eq $true) { Remove-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue; $o.rule = "removida" }
    else { $o.rule = "mantida (existia antes)" }
    Rename-Item -LiteralPath $state -NewName ("firewall-before.restored-{0}.json" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $after = [ordered]@{}
    foreach ($p in @(Get-NetFirewallProfile -PolicyStore ActiveStore)) { $after[[string]$p.Name] = ("$($p.Enabled)" -eq "True") }
    $o.after = $after
    $o.ok = $true
} catch { $o.error = $_.Exception.Message }
"FW " + ($o | ConvertTo-Json -Compress -Depth 3)
'@
    $nets = ($FwInternal | ForEach-Object { '"' + $_ + '"' }) -join ","
    $agentHost = ([Uri]$ServidorURL).Host
    $remote = $(if ($Action -eq "FirewallOn") { $fwOn } else { $fwBack }).Replace("__FW3P__", $Fw3pSnippet).Replace("__RULE__", $FwRuleName).Replace("__NETS__", $nets).Replace("__HOST__", $agentHost)
    $res = Invoke-RemoteMany $targets $remote $Throttle
    function Format-Fw($h) {
        if (-not $h) { return "?" }
        return (@(foreach ($n in "Domain", "Private", "Public") { "{0}={1}" -f $n.Substring(0, 3), $(if ($h.$n -eq $true) { "on" } elseif ($h.$n -eq $false) { "off" } else { "?" }) }) -join " ")
    }
    $rows = foreach ($t in $targets) {
        $r = $res[$t.Id]
        $j = Get-TaggedJson $r.Output "FW"
        if (-not $j) {
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $(if ($r.Error) { $r.Error } else { "saida sem linha FW" }) })
            continue
        }
        [pscustomobject]@{
            Hostname = $t.Hostname; Loja = $t.StoreKey; Antes = Format-Fw $j.before; Depois = Format-Fw $j.after
            Mudou = $(if ($j.changed) { $j.changed } else { "-" }); Regra = $j.rule
            Result = $(if ($j.ok -eq $true) { "OK" } else { "ERRO: $($j.error)" })
        }
    }
    $rows | Format-Table -AutoSize -Wrap | Out-String -Width 250 | Write-Host
    $bad = @($rows | Where-Object { $_.Result -ne "OK" })
    if ($bad.Count -gt 0) { Write-Host "com erro ($($bad.Count)): $(($bad | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Red }
    Write-Host ("OK: {0} de {1} alvos" -f @($rows | Where-Object { $_.Result -eq "OK" }).Count, $targets.Count) -ForegroundColor Green
    Write-DecisionLog $(if ($Action -eq "FirewallOn") { "liga Firewall do Windows (perfis desligados) + regra $FwRuleName liberando rede interna; estado original em ProgramData\IPBanSaaS\firewall-before.json" } else { "rollback do FirewallOn a partir do firewall-before.json" })
    Show-Pending
    return
}

# --- Status -----------------------------------------------------------------
$StatusDetailScript = @'
$log = "C:\IPBan\install-services.log"
if (Test-Path $log) { Get-Content $log -Tail 25 } else { "install-services.log ainda nao existe" }
"--- processos ---"
Get-CimInstance Win32_Process -Filter "Name='DigitalRuby.IPBan.exe' OR Name='CompanionAgent.exe'" | ForEach-Object { "{0} PID {1} desde {2}: {3}" -f $_.Name, $_.ProcessId, $_.CreationDate, $_.ExecutablePath }
$lf = "C:\IPBan\logfile.txt"
if (Test-Path $lf) { "logfile.txt ultima escrita: {0}" -f (Get-Item $lf).LastWriteTime }
"--- arquivos ---"
"IPBan exe em C:\IPBan: {0}" -f (Test-Path "C:\IPBan\DigitalRuby.IPBan.exe")
$roots = @("C:\IPBan", "C:\CompanionAgent", "C:\bruno-deploy", "C:\IPBanSaaS", "C:\Program Files") + @(Get-ChildItem "C:\Users" -Directory -ErrorAction SilentlyContinue | ForEach-Object { "$($_.FullName)\Desktop"; "$($_.FullName)\Downloads" })
foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    Get-ChildItem $r -Filter "CompanionAgent.exe" -Recurse -Depth 3 -ErrorAction SilentlyContinue | ForEach-Object {
        $cfg = Join-Path $_.DirectoryName "appsettings.json"
        $tok = $null; $url = $null
        if (Test-Path $cfg) { $j = Get-Content $cfg -Raw | ConvertFrom-Json; $tok = $j.CompanionAgent.ApiToken; $url = $j.CompanionAgent.CentralServerBaseUrl }
        "Companion: {0} | {1:N1} MB | appsettings={2} | token={3} chars | central={4}" -f $_.FullName, ($_.Length/1MB), (Test-Path $cfg), ("$tok").Length, $url
    }
}
"--- servicos ---"
Get-Service IPBan, IPBanCompanion -ErrorAction SilentlyContinue | ForEach-Object { "{0}: {1} ({2})" -f $_.Name, $_.Status, $_.StartType }
"--- tarefa ---"
$tk = Get-ScheduledTask -TaskName "IPBanSaaS-InstallServices" -ErrorAction SilentlyContinue
if ($tk) { "estado: {0} | ultimo resultado: {1}" -f $tk.State, (Get-ScheduledTaskInfo $tk).LastTaskResult }
"--- override imposto ---"
$ovDir = "C:\IPBan"
$svc0 = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'" -ErrorAction SilentlyContinue
if ($svc0) { try { $d0 = (Get-Content (Join-Path (Split-Path ($svc0.PathName -replace '"', '')) "appsettings.json") -Raw | ConvertFrom-Json).CompanionAgent.IpBanDirectory; if ($d0) { $ovDir = $d0 } } catch { } }
$ovPath = Join-Path $ovDir "ipban.override.config"
if (Test-Path $ovPath) {
    try {
        $ox = [xml](Get-Content $ovPath -Raw)
        $vals = foreach ($k in "UseDefaultBannedIPAddressHandler", "ProcessInternalIPAddresses") {
            $n = @($ox.configuration.appSettings.add | Where-Object { $_.key -eq $k }) | Select-Object -Last 1
            $v = if ($n) { [string]$n.value } else { "(ausente)" }
            "{0}={1}{2}" -f $k, $v, $(if ($v -ne "false") { " ATENCAO (deveria ser false)" } else { "" })
        }
        "{0}: {1}" -f $ovPath, ($vals -join " | ")
    } catch { "ATENCAO: override ilegivel em ${ovPath}: $($_.Exception.Message)" }
} elseif (Get-Service IPBan -ErrorAction SilentlyContinue) { "ATENCAO: override nao existe em $ovPath (IPBan instalado com o handler padrao)" }
else { "override nao existe em $ovPath (IPBan nao instalado)" }
"--- lista negra ---"
$svc = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'" -ErrorAction SilentlyContinue
if ($svc) {
    $cdir = Split-Path ($svc.PathName -replace '"', '')
    $cj = Get-Content (Join-Path $cdir "appsettings.json") -Raw | ConvertFrom-Json
    $ipdir = $cj.CompanionAgent.IpBanDirectory
    "IpBanDirectory do Companion: {0} (existe={1})" -f $ipdir, (Test-Path $ipdir)
    $ov = Join-Path $ipdir "ipban.override.config"
    if (Test-Path $ov) {
        $ovx = [xml](Get-Content $ov -Raw)
        $bl = ($ovx.configuration.appSettings.add | Where-Object { $_.key -eq "Blacklist" }).value
        "override: {0} | Blacklist: {1} IPs" -f (Get-Item $ov).LastWriteTime, @("$bl" -split "," | Where-Object { $_ }).Count
    } else { "override nao existe em $ov" }
    # Quem segura o override aberto (Restart Manager do Windows, so leitura).
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class RmProbe {
  [StructLayout(LayoutKind.Sequential)] struct UNIQUE_PROCESS { public int pid; public System.Runtime.InteropServices.ComTypes.FILETIME t; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct INFO {
    public UNIQUE_PROCESS p; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string app;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string svc; public int type; public int status; public uint sess; [MarshalAs(UnmanagedType.Bool)] public bool restartable; }
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint h, int f, string key);
  [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint h);
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint h, uint n, string[] files, uint a, IntPtr b, uint c, string[] d);
  [DllImport("rstrtmgr.dll")] static extern int RmGetList(uint h, out uint need, ref uint n, [In, Out] INFO[] infos, ref uint reason);
  public static string Who(string path) {
    uint h; if (RmStartSession(out h, 0, Guid.NewGuid().ToString()) != 0) return "RmStartSession falhou";
    try {
      RmRegisterResources(h, 1, new[] { path }, 0, IntPtr.Zero, 0, null);
      uint need = 0, n = 0, reason = 0; RmGetList(h, out need, ref n, null, ref reason);
      if (need == 0) return "ninguem";
      var arr = new INFO[need]; n = need; RmGetList(h, out need, ref n, arr, ref reason);
      var r = new List<string>(); foreach (var i in arr) r.Add(i.app + " (pid " + i.p.pid + (i.svc != "" ? ", servico " + i.svc : "") + ")");
      return string.Join("; ", r);
    } finally { RmEndSession(h); }
  }
}
"@ -ErrorAction SilentlyContinue
    "override aberto por: {0}" -f [RmProbe]::Who($ov)
    "atributos do override: {0}" -f (Get-Item $ov -Force).Attributes
}
# Regras criadas pelo IPBan via COM: o nome fica no DisplayName (Name e um GUID).
$rules = @(Get-NetFirewallRule -DisplayName "IPBan_GlobalBlacklist*" -ErrorAction SilentlyContinue)
$ruleInfo = $rules | ForEach-Object {
    $n = @(($_ | Get-NetFirewallAddressFilter).RemoteAddress).Count
    "{0}={1} IPs ({2}, {3})" -f $_.DisplayName, $n, $_.Action, $(if ($_.Enabled -eq 'True') { 'ativa' } else { 'DESATIVADA' })
}
"regras de firewall GlobalBlacklist: {0} -- {1}" -f $rules.Count, ($ruleInfo -join "; ")
Get-WinEvent -FilterHashtable @{ LogName = "Application"; StartTime = (Get-Date).AddHours(-2) } -MaxEvents 400 -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -match "Companion" -and $_.Level -le 3 } | Select-Object -First 3 |
    ForEach-Object { "[{0}] {1}" -f $_.TimeCreated, (($_.Message -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^(Category|EventId):' } | Select-Object -First 8) -join " / ") }
'@

$StatusLineScript = @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{ result = "(sem log)"; ipban = "ausente"; companion = "ausente"; blacklist = $null; handler = "(sem override)"; internal = "(sem override)"; rules = 0; ruleIps = 0; task = $null }
$log = "C:\IPBan\install-services.log"
if (Test-Path $log) {
    $m = Select-String -LiteralPath $log -Pattern "RESULT: " | Select-Object -Last 1
    if ($m) { $l = $m.Line; $r.result = $l.Substring(0, [Math]::Min(200, $l.Length)) }
}
$s = Get-Service IPBan; if ($s) { $r.ipban = "$($s.Status)/$($s.StartType)" }
$s = Get-Service IPBanCompanion; if ($s) { $r.companion = "$($s.Status)/$($s.StartType)" }
$ipdir = "C:\IPBan"
$svc = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'"
if ($svc) {
    $cj = Get-Content (Join-Path (Split-Path ($svc.PathName -replace '"', '')) "appsettings.json") -Raw | ConvertFrom-Json
    if ($cj.CompanionAgent.IpBanDirectory) { $ipdir = $cj.CompanionAgent.IpBanDirectory }
}
$ov = Join-Path $ipdir "ipban.override.config"
if (Test-Path $ov) {
    try {
        $ovx = [xml](Get-Content $ov -Raw)
        $bl = ($ovx.configuration.appSettings.add | Where-Object { $_.key -eq "Blacklist" }).value
        $r.blacklist = @("$bl" -split "," | Where-Object { $_ }).Count
        # Valores impostos pelo instalador (cobre o "RESULT: OK (aviso: override nao imposto)")
        $n = @($ovx.configuration.appSettings.add | Where-Object { $_.key -eq "UseDefaultBannedIPAddressHandler" }) | Select-Object -Last 1
        $r.handler = if ($n) { [string]$n.value } else { "(ausente)" }
        $n = @($ovx.configuration.appSettings.add | Where-Object { $_.key -eq "ProcessInternalIPAddresses" }) | Select-Object -Last 1
        $r.internal = if ($n) { [string]$n.value } else { "(ausente)" }
    } catch { $r.handler = "(ilegivel)"; $r.internal = "(ilegivel)" }
}
$rules = @(Get-NetFirewallRule -DisplayName "IPBan_GlobalBlacklist*")
$r.rules = $rules.Count
foreach ($x in $rules) { $r.ruleIps += @(($x | Get-NetFirewallAddressFilter).RemoteAddress).Count }
$tk = Get-ScheduledTask -TaskName "IPBanSaaS-InstallServices"
if ($tk) { $r.task = "{0}/{1}" -f $tk.State, (Get-ScheduledTaskInfo $tk).LastTaskResult }
"STS " + ($r | ConvertTo-Json -Compress)
'@

if ($Action -eq "Status") {
    if ($PSCmdlet.ParameterSetName -eq "Hostname") {
        $t = $targets[0]
        $r = (Invoke-RemoteMany @($t) $StatusDetailScript 1)[$t.Id]
        if ($r.Output) { Write-Host $r.Output }
        if ($r.Error) { Write-Host $r.Error -ForegroundColor Yellow }
        if ($r.NoResponse) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = $r.Error }) }
        Write-Section "central ($CentralBaseUrl, loja $($t.StoreKey))"
        $cv = Get-CentralView @($t.StoreKey)
        $cs = Format-CentralState $cv $t
        Write-Host "  $cs" -ForegroundColor $(if ($cs -match "ATRASADO|sem cadastro|HTTP|nao consultado") { "Yellow" } else { "Green" })
        Show-Pending
        return
    }
    $res = Invoke-RemoteMany $targets $StatusLineScript $Throttle
    $cv = Get-CentralView @($targets | ForEach-Object { $_.StoreKey } | Sort-Object -Unique)
    $rows = foreach ($t in $targets) {
        $r = $res[$t.Id]
        $cs = Format-CentralState $cv $t
        $j = Get-TaggedJson $r.Output "STS"
        if (-not $j) {
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = "$(if ($r.Error) { $r.Error } else { 'saida sem linha STS' }) | central: $cs" })
            continue
        }
        # Override fora do imposto (ou ausente/ilegivel com IPBan instalado) = ATENCAO
        $ovTxt = "handler=$($j.handler) internas=$($j.internal)"
        if ($j.ipban -ne "ausente" -and ("$($j.handler)" -ne "false" -or "$($j.internal)" -ne "false")) { $ovTxt = "ATENCAO $ovTxt" }
        [pscustomobject]@{
            Hostname = $t.Hostname; Loja = $t.StoreKey; IPBan = $j.ipban; Companion = $j.companion
            Blacklist = $j.blacklist; Override = $ovTxt; Regras = "$($j.rules) ($($j.ruleIps) IPs)"; Tarefa = $j.task
            Central = $cs; Result = $j.result
        }
    }
    $rows | Format-Table -AutoSize -Wrap | Out-String -Width 300 | Write-Host
    $warn = @($rows | Where-Object { $_.Override -like "ATENCAO*" })
    if ($warn.Count -gt 0) { Write-Host "override fora do imposto (handler/internas != false): $(($warn | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Red }
    $late = @($rows | Where-Object { $_.Central -match "ATRASADO|sem cadastro" })
    if ($late.Count -gt 0) { Write-Host "central: heartbeat atrasado ou sem cadastro: $(($late | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    Show-Pending
    return
}

# --- Bans / Unban / RdpGuardProbe (17/12/2026) -----------------------------------
# Pre-condicoes do Andre para trocar o RDPGuard pelo IPBan: (1) provar que o IPBan bane
# sozinho quem erra a senha no RDP (Bans antes/depois + Unban no fim do teste);
# (2) migrar os IPs banidos no RDPGuard; (3) entender por que o SERGIO so acessa a pasta
# da WIN-RS6C9BGDIJ5 com o IP na whitelist do RDPGuard. Tudo em segundo plano, sem tela.
# Trechos comuns: IP alvo (ja validado/normalizado) e regex que nao casa dentro de outro
# IP (1.2.3.4 nao pega 11.2.3.45). Regra do IPBan guarda o host como /32 ou /255.255.255.255.
$IpCommon = @'
$ip = "__IP__"
$ipRx = $null
if ($ip) {
    $e = [regex]::Escape($ip)
    if ($ip -match ':') { $ipRx = "(?<![0-9A-Fa-f:])$e(?![0-9A-Fa-f:])" } else { $ipRx = "(?<![\d.])$e(?!\d|\.\d)" }
}
function Get-Cut([string]$s, [int]$n = 220) { if ($s.Length -gt $n) { $s.Substring(0, $n) + "..." } else { $s } }
function Get-HostAddr([string]$a) { $a -replace '/(32|128|255\.255\.255\.255)$', '' }
# 4625: [5] conta [6] dominio [7] status [9] substatus [10] tipo de logon [13] estacao [18] processo [19] IP
function Format-4625($ev) {
    $p = $ev.Properties
    # sub 0xC0000064 = conta inexistente: e onde aparece senha digitada no campo usuario -> mascara
    $acct = "$($p[5].Value)"
    if (("{0:X8}" -f $p[9].Value) -eq "C0000064") { $acct = "<inexistente len=$($acct.Length)>" }
    "conta={0}\{1} status=0x{2:X8} sub=0x{3:X8} tipo={4} estacao={5} proc={6}" -f $p[6].Value, $acct, $p[7].Value, $p[9].Value, $p[10].Value, $p[13].Value, ("$($p[18].Value)" -replace '^.*\\', '')
}
'@
function Get-IpScript([string]$body) { return ($IpCommon + "`n" + $body).Replace("__IP__", "$Ip") }

if ($Action -eq "Bans") {
    $bansRemote = Get-IpScript @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{ etapa = "inicio"; ipIn = @() }
function Out-Ban { "BANS " + ($r | ConvertTo-Json -Compress -Depth 4) }
$dir = "C:\IPBan"
$svc = Get-CimInstance Win32_Service -Filter "Name='IPBan'"
if ($svc) {
    $r.ipban = "$($svc.State)/$($svc.StartMode)"
    $exe = $svc.PathName -replace '^"([^"]+)".*$', '$1'
    if ($exe) { $dir = Split-Path $exe }
} else { $r.ipban = "servico ausente" }
$r.dir = $dir
$r.etapa = "regras"; Out-Ban
$rules = @(); $blocked = New-Object System.Collections.Generic.List[string]; $ipIn = @()
foreach ($fr in @(Get-NetFirewallRule -DisplayName "IPBan_*")) {
    $addrs = @(($fr | Get-NetFirewallAddressFilter).RemoteAddress | ForEach-Object { Get-HostAddr "$_" })
    $rules += "{0}={1} ({2} {3} {4})" -f $fr.DisplayName, $addrs.Count, $fr.Direction, $fr.Action, $(if ("$($fr.Enabled)" -eq "True") { "ativa" } else { "DESATIVADA" })
    if ($fr.DisplayName -like "IPBan_Block_*") { foreach ($a in $addrs) { $blocked.Add($a) } }
    if ($ip -and ($addrs -contains $ip)) { $ipIn += $fr.DisplayName }
}
$r.rules = $rules
$r.blockedCount = $blocked.Count
$r.blocked = @($blocked | Select-Object -First 40)
$r.ipIn = $ipIn
foreach ($f in "ban", "unban") {
    $fp = Join-Path $dir "$f.txt"
    $r["${f}Txt"] = $(if (Test-Path -LiteralPath $fp) { "{0} linha(s)" -f @(Get-Content -LiteralPath $fp | Where-Object { "$_".Trim() }).Count } else { "nao existe" })
}
# Auditoria "Logon" (GUID, independe do idioma): sem Falha o Windows nao gera 4625
$ap = @(auditpol /get /subcategory:"{0CCE9215-69AE-11D9-BED3-505054503030}" 2>$null | Where-Object { "$_".Trim() }) | Select-Object -Last 1
$r.auditLogon = Get-Cut ("$ap".Trim() -replace '\s{2,}', ' | ')
$r.etapa = "log"; Out-Ban
$lf = Join-Path $dir "logfile.txt"
if (Test-Path -LiteralPath $lf) {
    $tail = @(Get-Content -LiteralPath $lf -Tail 4000)
    if ($tail.Count -eq 0) { $r.log = @("logfile.txt existe mas nao foi lido (vazio ou travado)") }
    else {
        $pat = if ($ipRx) { $ipRx } else { 'ban|login fail|failed login' }
        $r.log = @($tail | Where-Object { $_ -match $pat } | Select-Object -Last 15 | ForEach-Object { Get-Cut "$_" })
    }
} else { $r.log = @("logfile.txt nao existe em $dir") }
$r.etapa = "eventos"; Out-Ban
$day = "TimeCreated[timediff(@SystemTime) <= 86400000]"
if ($ip) {
    $ev = @(Get-WinEvent -LogName Security -FilterXPath "*[System[(EventID=4625) and $day]] and *[EventData[Data[@Name='IpAddress']='$ip']]" -MaxEvents 500)
    $r.f4625 = $ev.Count
    $r.f4625Ult = @($ev | Select-Object -First 3 | ForEach-Object { "{0:dd/MM HH:mm:ss} {1}" -f $_.TimeCreated, (Format-4625 $_) })
    $r.f4625SemIp1h = @(Get-WinEvent -LogName Security -FilterXPath "*[System[(EventID=4625) and TimeCreated[timediff(@SystemTime) <= 3600000]]] and *[EventData[Data[@Name='IpAddress']='-']]" -MaxEvents 500).Count
    # Compara os dados do evento (nao o Message: renderizar 300 mensagens come o limite de 30s)
    $e140 = @(Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational"; Id = 140; StartTime = (Get-Date).AddHours(-24) } -MaxEvents 300 |
        Where-Object { @($_.Properties | Where-Object { "$($_.Value)" -eq $ip }).Count })
    $r.rdp140 = $e140.Count
    $r.rdp140Ult = $(if ($e140.Count) { "{0:dd/MM HH:mm:ss}" -f $e140[0].TimeCreated } else { "" })
} else {
    $ev = @(Get-WinEvent -LogName Security -FilterXPath "*[System[(EventID=4625) and $day]]" -MaxEvents 1500)
    $r.f4625Total = $ev.Count
    $r.top = @($ev | ForEach-Object { "$($_.Properties[19].Value)" } | Group-Object | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object { "{0}={1}" -f $_.Name, $_.Count })
}
$r.etapa = "fim"; Out-Ban
'@
    $t = $targets[0]
    $r = (Invoke-RemoteMany @($t) $bansRemote 1)[$t.Id]
    $j = Get-TaggedJson $r.Output "BANS"
    if (-not $j) {
        Write-Host "[$($t.Hostname)] sem linha BANS: $($r.Error)" -ForegroundColor Yellow
        if ($r.Output) { Write-Host $r.Output }
        if ($r.NoResponse) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = $r.Error }) }
        Show-Pending; return
    }
    Write-Section "IPBan em $($t.Hostname) (servico $($j.ipban), pasta $($j.dir))"
    Write-Host "  regras IPBan_*: $(if (@($j.rules).Count) { @($j.rules) -join '; ' } else { 'nenhuma' })"
    Write-Host "  banidos (IPBan_Block_*): $($j.blockedCount)$(if ($j.blockedCount) { ' -- ' + (@($j.blocked) -join ', ') })"
    Write-Host "  ban.txt: $($j.banTxt) | unban.txt: $($j.unbanTxt)"
    Write-Host "  auditoria Logon: $($j.auditLogon)" -ForegroundColor $(if ("$($j.auditLogon)" -match 'Fail|Falha') { "Gray" } else { "Yellow" })
    if ($Ip) {
        $ipIn = @(@($j.ipIn) | Where-Object { $_ })
        $inBlock = @($ipIn | Where-Object { $_ -like "IPBan_Block_*" })
        $txt = if ($ipIn.Count) { "SIM: $($ipIn -join ', ')" } elseif ($j.etapa -eq "inicio") { "? (parou antes de ler as regras)" } else { "nao" }
        Write-Host "  $Ip esta em regra do IPBan? $txt" -ForegroundColor $(if ($inBlock.Count) { "Green" } else { "White" })
        Write-Host "  4625 (falha de logon) do IP nas ultimas 24h: $($j.f4625)"
        @($j.f4625Ult) | Where-Object { $_ } | ForEach-Object { Write-Host "     $_" }
        Write-Host "  RdpCoreTS 140 (senha errada no RDP) do IP nas ultimas 24h: $($j.rdp140) $(if ($j.rdp140Ult) { "(ultimo $($j.rdp140Ult))" })"
        Write-Host "  4625 SEM IP na ultima hora (NLA sem origem): $($j.f4625SemIp1h)"
    } else {
        Write-Host "  4625 nas ultimas 24h: $($j.f4625Total) | por IP: $(@($j.top) -join ', ')"
    }
    Write-Host "  logfile.txt ($(if ($Ip) { "linhas com $Ip" } else { 'ban/falha de login' }), ate 15):"
    @($j.log) | ForEach-Object { Write-Host "     $_" -ForegroundColor DarkGray }
    if ($j.etapa -ne "fim") { Write-Host "  PARCIAL: parou na etapa '$($j.etapa)' (canal mata o PowerShell aos 30s)" -ForegroundColor Yellow }
    Show-Pending
    return
}

if ($Action -eq "Unban") {
    $unbanRemote = Get-IpScript @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{ ok = $false; etapa = "inicio" }
# Relogio desde o inicio: o canal mata o PowerShell aos 30s (inicio do PS + leituras de regra contam)
$t0 = [Diagnostics.Stopwatch]::StartNew()
function Out-Unb { "UNB " + ($r | ConvertTo-Json -Compress -Depth 4) }
function Get-RulesWithIp([string]$like) {
    @(Get-NetFirewallRule -DisplayName $like | Where-Object {
        @(($_ | Get-NetFirewallAddressFilter).RemoteAddress | ForEach-Object { Get-HostAddr "$_" }) -contains $ip
    } | ForEach-Object { $_.DisplayName })
}
try {
    $svc = Get-CimInstance Win32_Service -Filter "Name='IPBan'"
    if (-not $svc) { throw "servico IPBan nao existe" }
    if ($svc.State -ne "Running") { throw "servico IPBan esta $($svc.State): ninguem processaria o unban.txt" }
    $dir = Split-Path ($svc.PathName -replace '^"([^"]+)".*$', '$1')
    $r.global = @(Get-RulesWithIp "IPBan_GlobalBlacklist*")
    $blk = @(Get-RulesWithIp "IPBan_Block_*")
    $r.antes = $blk
    if ($blk.Count -eq 0) { $r.ok = $true; $r.etapa = "nao banido (nada gravado)" }
    else {
        # Mesmo mecanismo do Companion (comando unban): IPBan le unban.txt da pasta dele
        $uf = Join-Path $dir "unban.txt"
        $old = ""
        if (Test-Path -LiteralPath $uf) { $old = [IO.File]::ReadAllText($uf) }
        if (@($old -split "`r?`n" | ForEach-Object { $_.Trim() }) -notcontains $ip) {
            $pre = if ($old -and -not $old.EndsWith("`n")) { "`r`n" } else { "" }
            [IO.File]::AppendAllText($uf, "$pre$ip`r`n")
        }
        $r.etapa = "gravado em $uf"; Out-Unb
        $sw = [Diagnostics.Stopwatch]::StartNew()
        do { Start-Sleep -Seconds 2; $now = @(Get-RulesWithIp "IPBan_Block_*") } while ($now.Count -gt 0 -and $t0.Elapsed.TotalSeconds -lt 20)
        $r.depois = $now
        $r.esperou = [int]$sw.Elapsed.TotalSeconds
        $r.ok = ($now.Count -eq 0)
        $r.etapa = "fim"
    }
} catch { $r.erro = "$($_.Exception.Message)" }
Out-Unb
'@
    $t = $targets[0]
    Write-DecisionLog "pedido de desbanir $Ip no IPBan (unban.txt)"
    $r = (Invoke-RemoteMany @($t) $unbanRemote 1)[$t.Id]
    $j = Get-TaggedJson $r.Output "UNB"
    $res = if (-not $j) { "sem resposta" } elseif ($j.erro) { "erro: $($j.erro)" } elseif (-not @(@($j.antes) | Where-Object { $_ }).Count) { "nada gravado (nao banido)" } elseif ($j.ok) { "desbanido" } else { "gravado, sem confirmacao" }
    Add-Content -Path (Join-Path $PSScriptRoot "..\.claude\decision.log") -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm')] MEDIUM | Unban $Ip em $($t.Hostname) | resultado: $res"
    if (-not $j) {
        Write-Host "[$($t.Hostname)] sem linha UNB: $($r.Error) -- conferir com -Action Bans -Ip $Ip" -ForegroundColor Yellow
        if ($r.Output) { Write-Host $r.Output }
        if ($r.NoResponse) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = $r.Error }) }
        Show-Pending; return
    }
    Write-Section "Unban $Ip em $($t.Hostname)"
    if ($j.erro) { Write-Host "  ERRO: $($j.erro)" -ForegroundColor Red }
    elseif (-not @(@($j.antes) | Where-Object { $_ }).Count) { Write-Host "  $Ip nao estava em regra IPBan_Block_* -- nada gravado" }
    elseif ($j.ok) { Write-Host "  OK: saiu de $(@($j.antes) -join ', ') em ~$($j.esperou)s" -ForegroundColor Green }
    elseif ($j.etapa -eq "fim") { Write-Host "  pedido gravado, mas ainda em $(@($j.depois) -join ', ') apos $($j.esperou)s -- conferir em 1 min com -Action Bans -Ip $Ip" -ForegroundColor Yellow }
    else { Write-Host "  parou na etapa '$($j.etapa)' -- conferir em 1 min com -Action Bans -Ip $Ip" -ForegroundColor Yellow }
    if (@($j.global).Count) { Write-Host "  ATENCAO: $Ip esta tambem em $(@($j.global) -join ', ') (lista da loja, Bloqueio de IPs do Delirio) -- unban local nao tira" -ForegroundColor Yellow }
    Show-Pending
    return
}

if ($Action -eq "RdpGuardProbe") {
    $rgRemote = Get-IpScript @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{ etapa = "inicio" }
function Out-Rg { "RDPG " + ($r | ConvertTo-Json -Compress -Depth 4) }
$svcs = @(Get-CimInstance Win32_Service -Filter "Name LIKE '%rdpguard%' OR DisplayName LIKE '%rdpguard%' OR PathName LIKE '%rdpguard%'" -OperationTimeoutSec 8)
$r.svcs = @($svcs | ForEach-Object { "{0}[{1}/{2}]" -f $_.Name, $_.State, $_.StartMode })
$dirs = New-Object System.Collections.Generic.List[string]
foreach ($s in $svcs) {
    $exe = $s.PathName -replace '^"([^"]+)".*$', '$1' -replace '\s+-.*$', ''
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        $r.versao = "$((Get-Item -LiteralPath $exe).VersionInfo.FileVersion) ($exe)"
        $dirs.Add((Split-Path $exe))
    }
}
foreach ($d in "$env:ProgramFiles\RdpGuard", "${env:ProgramFiles(x86)}\RdpGuard", "$env:ProgramData\RdpGuard") { if (Test-Path -LiteralPath $d) { $dirs.Add($d) } }
$dirs = @($dirs | Sort-Object -Unique)
$r.dirs = $dirs
$r.etapa = "arquivos"; Out-Rg
$v4 = '(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])'
$files = @(); $textFiles = @()
foreach ($d in $dirs) {
    foreach ($f in @(Get-ChildItem -LiteralPath $d -Recurse -File -Depth 2 | Where-Object { $_.Extension -notmatch '^\.(exe|dll|pdb|chm|ico|png|manifest|sys|cat|inf)$' })) {
        $info = "{0} {1:N0}KB {2:dd/MM/yyyy HH:mm}" -f $f.FullName, ($f.Length / 1KB), $f.LastWriteTime
        if ($f.Length -le 4MB -and $f.Extension -match '^(\.(txt|log|xml|ini|config|json|csv|dat|cfg))?$') {
            $textFiles += $f
            # Get-Content abre com FileShare.ReadWrite (log aberto pelo RDPGuard); $txt zerado
            # antes: com SilentlyContinue, falha deixaria o valor do arquivo anterior
            $txt = $null
            $txt = Get-Content -LiteralPath $f.FullName -Raw
            if ($null -eq $txt) { $info += " ipv4=?(nao lido)" }
            else { $info += " ipv4=" + @([regex]::Matches($txt, $v4) | ForEach-Object { $_.Value } | Sort-Object -Unique).Count }
        }
        $files += $info
    }
}
$r.files = @($files | Select-Object -First 40)
$r.filesTotal = $files.Count
$r.etapa = "firewall"; Out-Rg
$r.fw = @(Get-NetFirewallRule | Where-Object { "$($_.DisplayName) $($_.Group) $($_.Description)" -match 'rdp\s*guard' } | Select-Object -First 15 | ForEach-Object {
    $a = @(($_ | Get-NetFirewallAddressFilter).RemoteAddress)
    "{0}: {1}/{2} {3} {4} endereco(s) [{5}]" -f $_.DisplayName, $_.Direction, $_.Action, $(if ("$($_.Enabled)" -eq "True") { "ativa" } else { "desativada" }), $a.Count, (($a | Select-Object -First 3) -join ",")
})
$r.etapa = "registro"; Out-Rg
# So NOMES de valores (o registro pode guardar licenca)
$reg = @()
foreach ($root in "HKLM:\SOFTWARE", "HKLM:\SOFTWARE\WOW6432Node") {
    foreach ($k in @(Get-ChildItem $root; Get-ChildItem "$root\*") | Where-Object { $_.PSChildName -match 'rdp\s*guard' } | Select-Object -First 4) {
        $reg += Get-Cut ("{0}: valores={1}; subchaves={2}" -f $k.Name, (@($k.GetValueNames()) -join ","), (@($k.GetSubKeyNames()) -join ","))
    }
}
$r.reg = $reg
if ($ip) {
    $r.etapa = "logs"; Out-Rg
    $hits = @(); $lines = @()
    # So .log/.txt: linha de .xml/.ini pode trazer licenca/e-mail junto do IP
    foreach ($f in @($textFiles | Where-Object { $_.Extension -match '^\.(log|txt)$' })) {
        $m = @(Get-Content -LiteralPath $f.FullName -Tail 5000 | Where-Object { $_ -match $ipRx })
        if ($m.Count) { $hits += "{0}: {1} linha(s)" -f $f.Name, $m.Count; $lines += @($m | Select-Object -Last 8 | ForEach-Object { Get-Cut ("[{0}] {1}" -f $f.Name, $_) }) }
    }
    $r.ipArquivos = $hits
    $r.ipLinhas = @($lines | Select-Object -Last 20)
    $r.etapa = "eventos"; Out-Rg
    $old = Get-WinEvent -LogName Security -MaxEvents 1 -Oldest
    $r.securityDesde = $(if ($old) { "{0:dd/MM/yyyy HH:mm}" -f $old.TimeCreated } else { "?" })
    $month = "TimeCreated[timediff(@SystemTime) <= 2592000000]"
    $ev = @(Get-WinEvent -LogName Security -FilterXPath "*[System[(EventID=4625) and $month]] and *[EventData[Data[@Name='IpAddress']='$ip']]" -MaxEvents 3000)
    $r.f4625 = $ev.Count
    if ($ev.Count) {
        $r.f4625Periodo = "{0:dd/MM HH:mm} a {1:dd/MM HH:mm}" -f $ev[-1].TimeCreated, $ev[0].TimeCreated
        $r.f4625Grupos = @($ev | Group-Object { Format-4625 $_ } | Sort-Object Count -Descending | Select-Object -First 8 |
            ForEach-Object { "{0}x {1} (ultima {2:dd/MM HH:mm})" -f $_.Count, $_.Name, $_.Group[0].TimeCreated })
    }
    $r.etapa = "eventos4624"; Out-Rg
    # Logon com sucesso do mesmo IP: com qual conta ele entra quando funciona
    $ok = @(Get-WinEvent -LogName Security -FilterXPath "*[System[(EventID=4624) and $month]] and *[EventData[Data[@Name='IpAddress']='$ip']]" -MaxEvents 2000)
    $r.s4624 = $ok.Count
    $r.s4624Contas = @($ok | Group-Object { "{0}\{1} tipo={2}" -f $_.Properties[6].Value, $_.Properties[5].Value, $_.Properties[8].Value } | Sort-Object Count -Descending | Select-Object -First 4 |
        ForEach-Object { "{0}x {1} (ultima {2:dd/MM HH:mm})" -f $_.Count, $_.Name, $_.Group[0].TimeCreated })
}
$r.etapa = "fim"; Out-Rg
'@
    $res = Invoke-RemoteMany $targets $rgRemote $Throttle
    foreach ($t in $targets) {
        $r = $res[$t.Id]
        $j = Get-TaggedJson $r.Output "RDPG"
        if (-not $j) {
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $(if ($r.Error) { $r.Error } else { "saida sem linha RDPG" }) })
            continue
        }
        if (-not @($j.svcs).Count -and -not @($j.dirs).Count -and -not @($j.fw).Count -and -not $Ip) { Write-Host "[$($t.Hostname)] sem RDPGuard" -ForegroundColor DarkGray; continue }
        Write-Section "RDPGuard em $($t.Hostname) (loja $($t.StoreKey))"
        Write-Host "  servico : $(if (@($j.svcs).Count) { @($j.svcs) -join '; ' } else { 'nenhum' })   versao: $($j.versao)"
        Write-Host "  pastas  : $(@($j.dirs) -join '; ')"
        Write-Host "  arquivos ($($j.filesTotal), ate 40):"
        @($j.files) | ForEach-Object { Write-Host "     $_" }
        Write-Host "  firewall: $(if (@($j.fw).Count) { '' } else { 'nenhuma regra com RdpGuard' })"
        @($j.fw) | ForEach-Object { Write-Host "     $_" }
        Write-Host "  registro: $(if (@($j.reg).Count) { '' } else { 'nada' })"
        @($j.reg) | ForEach-Object { Write-Host "     $_" }
        if ($Ip) {
            Write-Host "  $Ip nos arquivos do RDPGuard: $(if (@($j.ipArquivos).Count) { @($j.ipArquivos) -join '; ' } else { 'nenhum' })" -ForegroundColor White
            @($j.ipLinhas) | ForEach-Object { Write-Host "     $_" -ForegroundColor DarkGray }
            Write-Host "  log Security cobre desde $($j.securityDesde)"
            Write-Host "  4625 (falha de logon) do IP em 30 dias: $($j.f4625) $(if ($j.f4625Periodo) { "($($j.f4625Periodo))" })" -ForegroundColor White
            @($j.f4625Grupos) | ForEach-Object { Write-Host "     $_" }
            Write-Host "  4624 (logon ok) do IP em 30 dias: $($j.s4624)" -ForegroundColor White
            @($j.s4624Contas) | ForEach-Object { Write-Host "     $_" }
        }
        if ($j.etapa -ne "fim") { Write-Host "  PARCIAL: parou na etapa '$($j.etapa)' (canal mata o PowerShell aos 30s)" -ForegroundColor Yellow }
    }
    Show-Pending
    return
}

# --- KasperskyProbe (so leitura) ----------------------------------------------
# Antes de tentar desinstalar o Kaspersky em segundo plano: versao, desinstalador
# (MSI ou setup), agente de gerencia (klnagent -> a senha/politica vem do console)
# e se a autodefesa bloqueia a leitura do registro do produto. Nada e alterado.
if ($Action -eq "KasperskyProbe") {
    $kav = @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{}
function Get-Cut([string]$s) { if ($s.Length -gt 200) { $s.Substring(0, 200) + "..." } else { $s } }
$prods = @()
foreach ($k in "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*", "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*") {
    foreach ($p in @(Get-ItemProperty $k | Where-Object { "$($_.DisplayName) $($_.Publisher)" -match 'Kaspersky' })) {
        $prods += [ordered]@{
            name = "$($p.DisplayName)"; ver = "$($p.DisplayVersion)"; msi = ("$($p.WindowsInstaller)" -eq "1")
            code = "$($p.PSChildName)"; un = (Get-Cut "$($p.UninstallString)"); quiet = (Get-Cut "$($p.QuietUninstallString)")
            noRemove = ("$($p.NoRemove)" -eq "1")
        }
    }
}
$r.prods = $prods
# Imprime o parcial a cada etapa: se o canal matar o PowerShell aos 30s, o host
# fica com a ultima linha KAV (e $r.etapa diz onde parou).
function Out-Kav { "KAV " + ($r | ConvertTo-Json -Compress -Depth 4) }
$r.etapa = "servicos"; Out-Kav
try {
    $r.svcs = (@(Get-CimInstance Win32_Service -Filter "DisplayName LIKE '%Kaspersky%' OR PathName LIKE '%Kaspersky%'" -OperationTimeoutSec 8 -ErrorAction Stop |
        ForEach-Object { "{0}[{1}/{2}]" -f $_.Name, $_.State, $_.StartMode }) -join "; ")
} catch { $r.svcs = "erro: " + "$($_.Exception.Message)".Trim() }
$r.procs = (@(Get-Process -Name avp, avpui, klnagent, ksde, ksdeui | ForEach-Object { $_.Name } | Select-Object -Unique) -join ",")
$r.netAgent = [bool](Get-Service -Name klnagent)
$kl = $null
foreach ($k in "HKLM:\SOFTWARE\WOW6432Node\KasperskyLab", "HKLM:\SOFTWARE\KasperskyLab") { if (Test-Path $k) { $kl = $k; break } }
if (-not $kl) { $r.klReg = "ausente" }
else {
    try { $sub = @(Get-ChildItem $kl -ErrorAction Stop | ForEach-Object { $_.PSChildName }); $r.klReg = "legivel: " + (($sub | Select-Object -First 8) -join ",") }
    catch { $r.klReg = "bloqueado (" + $_.Exception.GetType().Name + ")" }
}
$r.dirs = (@("$env:ProgramFiles\Kaspersky Lab", "${env:ProgramFiles(x86)}\Kaspersky Lab", "$env:ProgramData\Kaspersky Lab") | Where-Object { Test-Path $_ }) -join "; "
$r.etapa = "wsc"; Out-Kav
# Registro na Central de Seguranca do Windows: exe assinado ainda existe? Se nao,
# e sobra de desinstalacao incompleta (DP-ESC 15/12/2026: KSOS[on] sem nada instalado).
$wsc = @()
foreach ($cls in "AntiVirusProduct", "FirewallProduct") {
    try {
        foreach ($w in @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName $cls -OperationTimeoutSec 5 -ErrorAction Stop | Where-Object { "$($_.displayName)" -match 'Kaspersky' })) {
            $exe = [Environment]::ExpandEnvironmentVariables("$($w.pathToSignedProductExe)")
            $wsc += "{0}:{1} exe={2}" -f $cls, $w.displayName, $(if (-not $exe) { "vazio" } elseif (Test-Path -LiteralPath $exe) { "existe" } else { "SUMIU" })
        }
    } catch { $wsc += "${cls}:erro" }
}
$r.wsc = $wsc -join "; "
$r.etapa = "antivirus"; Out-Kav
try {
    $r.av = (@(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -OperationTimeoutSec 5 -ErrorAction Stop |
        ForEach-Object { "{0}[{1}]" -f $_.displayName, $(if ((([int64]$_.productState -shr 12) -band 0xF) -eq 1) { "on" } else { "off" }) } | Select-Object -Unique) -join "; ")
} catch { $r.av = "erro: " + "$($_.Exception.Message)".Trim() }
$r.etapa = "defender"; Out-Kav
try {
    $mp = Get-CimInstance -Namespace root/Microsoft/Windows/Defender -ClassName MSFT_MpComputerStatus -OperationTimeoutSec 8 -ErrorAction Stop
    $r.defender = "$($mp.AMRunningMode) rt=$($mp.RealTimeProtectionEnabled)"
} catch { $r.defender = "erro: " + "$($_.Exception.Message)".Trim() }
$r.etapa = "fim"; Out-Kav
'@
    $res = Invoke-RemoteMany $targets $kav $Throttle
    $rows = New-Object System.Collections.ArrayList
    foreach ($t in $targets) {
        $r = $res[$t.Id]
        $j = Get-TaggedJson $r.Output "KAV"
        if (-not $j) {
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $(if ($r.Error) { $r.Error } else { "saida sem linha KAV" }) })
            continue
        }
        $prods = @($j.prods)
        $inst = ($prods.Count -gt 0) -or ($j.svcs -and "$($j.svcs)" -notlike "erro:*") -or [bool]$j.procs
        $resto = [bool]$j.wsc -or [bool]$j.dirs -or ("$($j.klReg)" -ne "ausente" -and $j.klReg)
        [void]$rows.Add([pscustomobject]@{
            Hostname = $t.Hostname; StoreKey = $t.StoreKey; Id = $t.Id
            Kaspersky = $(if ($inst) { "instalado" } elseif ($resto) { "sobra" } else { "nao" })
            CentralSegurancaWindows = $j.wsc; Pastas = $j.dirs
            Produtos = (($prods | ForEach-Object { "$($_.name) $($_.ver)" }) -join " | ")
            MSI = (($prods | ForEach-Object { if ($_.msi) { "msi:$($_.code)" } else { "setup" } }) -join " | ")
            # MSI: UninstallString costuma ser "MsiExec /I{GUID}" (abre reparo); o certo e /x
            Desinstalador = (($prods | ForEach-Object { if ($_.msi -and $_.code) { "msiexec /x $($_.code) /qn" } elseif ($_.quiet) { "quiet: $($_.quiet)" } else { $_.un } }) -join " | ")
            UninstallString = (($prods | ForEach-Object { $_.un }) -join " | ")
            Etapa = $j.etapa
            NoRemove = (($prods | ForEach-Object { $_.noRemove }) -join "|")
            AgenteGerencia = $j.netAgent; RegistroKL = $j.klReg; Servicos = $j.svcs; Processos = $j.procs
            AntivirusWindows = $j.av; Defender = $j.defender
        })
    }
    $csv = Join-Path $PSScriptRoot ("kaspersky-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    $com = @($rows | Where-Object { $_.Kaspersky -ne "nao" })
    $nInst = @($com | Where-Object { $_.Kaspersky -eq "instalado" }).Count
    Write-Section "Kaspersky em $($com.Count) de $($rows.Count) maquinas que responderam: $nInst instalado, $($com.Count - $nInst) so sobra ($csv)"
    foreach ($x in $com) {
        Write-Host ("  [{0}] loja={1}  -> {2}" -f $x.Hostname, $x.StoreKey, $x.Kaspersky.ToUpper()) -ForegroundColor White
        Write-Host ("     produtos : {0}" -f $x.Produtos)
        Write-Host ("     WSC      : {0}" -f $x.CentralSegurancaWindows)
        Write-Host ("     pastas   : {0}" -f $x.Pastas)
        Write-Host ("     tipo     : {0}   NoRemove={1}" -f $x.MSI, $x.NoRemove)
        Write-Host ("     desinst. : {0}" -f $x.Desinstalador)
        Write-Host ("     gerencia : klnagent={0}   registro KasperskyLab={1}" -f $x.AgenteGerencia, $x.RegistroKL)
        Write-Host ("     servicos : {0}   processos: {1}" -f $x.Servicos, $x.Processos)
        Write-Host ("     Windows  : antivirus={0}   Defender={1}" -f $x.AntivirusWindows, $x.Defender)
        if ($x.Etapa -ne "fim") { Write-Host ("     PARCIAL  : parou na etapa '{0}' (canal mata o PowerShell aos 30s)" -f $x.Etapa) -ForegroundColor Yellow }
    }
    $parc = @($rows | Where-Object { $_.Etapa -ne "fim" -and $_.Kaspersky -eq "nao" })
    if ($parc.Count -gt 0) { Write-Host "resultado parcial (sem Kaspersky ate onde leu): $(($parc | ForEach-Object { "$($_.Hostname)@$($_.Etapa)" }) -join ', ')" -ForegroundColor Yellow }
    $ag = @($com | Where-Object { $_.AgenteGerencia -eq $true })
    if ($ag.Count -gt 0) { Write-Host "com agente de gerencia (klnagent; senha/politica costuma vir do console): $(($ag | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    Show-Pending
    return
}

# --- KasperskyWscClean --------------------------------------------------------
# Probe 15/12/2026: nenhum Kaspersky rodando na frota, mas 5 maquinas ficaram com o
# registro do Kaspersky Small Office Security na Central de Seguranca do Windows
# (FirewallProduct/AntiVirusProduct) apontando pra um exe que nao existe mais. O
# FirewallOn ve esse "firewall de terceiro" e recusa. Aqui: remove SO a instancia
# Kaspersky cujo pathToSignedProductExe nao existe; exe presente fica. Nada roda se
# houver processo do Kaspersky. Backup das propriedades em
# C:\ProgramData\IPBanSaaS\wsc-kaspersky-removido-<data>.json antes de remover. So FirewallProduct.
if ($Action -eq "KasperskyWscClean") {
    $kwsc = @'
$r = [ordered]@{ ok = $false; etapa = "inicio"; removed = 0 }
function Out-Kw { "KWSC " + ($r | ConvertTo-Json -Compress -Depth 4) }
# Caminho do WSC -> existe? (sem aspas, variaveis expandidas). Vazio = $null (indeterminado)
function Test-WscExe([string]$p) {
    $p = [Environment]::ExpandEnvironmentVariables("$p".Trim().Trim('"'))
    if (-not $p) { return $null }
    return [bool](Test-Path -LiteralPath $p)
}
# Orfa = exe do produto informado e inexistente E exe de relatorio vazio ou inexistente.
function Test-WscOrphan($w) {
    $pe = Test-WscExe $w.pathToSignedProductExe
    $re = Test-WscExe $w.pathToSignedReportingExe
    return ($pe -eq $false) -and ($re -ne $true)
}
try {
    $ErrorActionPreference = "Stop"
    $run = @(Get-Process -Name avp, avpui, ksde, ksdeui -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Select-Object -Unique)
    if ($run.Count -gt 0) { throw "Kaspersky rodando ($($run -join ',')): nada alterado" }
    $r.etapa = "ler"
    # So FirewallProduct: e o que o FirewallOn checa. AntiVirusProduct fica (apagar
    # poderia religar o Defender se o outro AV nao estiver registrado como ativo).
    $orf = @(); $keep = @()
    foreach ($w in @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName FirewallProduct -OperationTimeoutSec 5 -ErrorAction Stop | Where-Object { "$($_.displayName)" -match 'Kaspersky' })) {
        if (Test-WscOrphan $w) { $orf += $w } else { $keep += "$($w.displayName) (exe existe ou sem caminho)" }
    }
    $r.kept = $keep -join "; "
    $r.found = $orf.Count
    if ($orf.Count -gt 0) {
        $r.etapa = "registro"
        $dir = Join-Path $env:ProgramData "IPBanSaaS"
        if (-not (Test-Path -LiteralPath $dir)) {
            $null = New-Item -ItemType Directory -Path $dir
            $null = & icacls.exe $dir /inheritance:r /grant "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" 2>&1
        }
        if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$dir e reparse point: nada alterado" }
        $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
        $bk = Join-Path $dir "wsc-kaspersky-removido-$stamp.json"
        $items = @($orf | ForEach-Object { [ordered]@{ displayName = "$($_.displayName)"; instanceGuid = "$($_.instanceGuid)"
            pathToSignedProductExe = "$($_.pathToSignedProductExe)"; pathToSignedReportingExe = "$($_.pathToSignedReportingExe)"
            productState = "$($_.productState)"; timestamp = "$($_.timestamp)" } })
        [IO.File]::WriteAllText($bk, (ConvertTo-Json -InputObject $items -Depth 4), [Text.Encoding]::ASCII)
        $r.backup = $bk
        # Copia da chave do provedor da WSC (melhor esforco; pode nao existir no Windows 11)
        $reg = Join-Path $dir "wsc-provider-$stamp.reg"
        $null = & reg.exe export "HKLM\SOFTWARE\Microsoft\Security Center\Provider" $reg /y 2>&1
        $r.regExport = $(if ($LASTEXITCODE -eq 0) { $reg } else { "nao exportado (exit $LASTEXITCODE)" })
        $r.etapa = "remover"; Out-Kw
        $errs = @()
        foreach ($o in $orf) {
            try { Remove-CimInstance -InputObject $o -OperationTimeoutSec 5 -ErrorAction Stop; $r.removed++ }
            catch { $errs += "$($o.displayName): " + "$($_.Exception.Message)".Trim() }
            Out-Kw
        }
        if ($errs.Count) { $r.err = $errs -join "; " }
    }
    $r.etapa = "conferir"
    $r.left = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName FirewallProduct -OperationTimeoutSec 5 -ErrorAction Stop |
        Where-Object { "$($_.displayName)" -match 'Kaspersky' -and (Test-WscOrphan $_) }).Count
__FW3P__
    $r.fw3p = if ($fw3pErr) { "erro: $fw3pErr" } elseif ($fw3p.Count) { $fw3p -join "; " } else { "nao" }
    # OK = sem orfao restante, sem erro E o FirewallOn passaria (nenhum firewall de terceiro)
    $r.ok = ($r.left -eq 0) -and -not $r.err -and ($r.fw3p -eq "nao")
} catch { $r.err = (@($r.err, ("[$($r.etapa)] " + "$($_.Exception.Message)".Trim())) | Where-Object { $_ }) -join "; " }
$r.etapa = "fim"; Out-Kw
'@
    $res = Invoke-RemoteMany $targets $kwsc.Replace("__FW3P__", $Fw3pSnippet) $Throttle
    Write-Section "Limpeza do registro orfao do Kaspersky (firewall) na Central de Seguranca do Windows"
    Write-Host "  depois dela o Windows pode avisar Firewall desligado ate o FirewallOn rodar: rodar o FirewallOn em seguida" -ForegroundColor Yellow
    foreach ($t in $targets) {
        $r = $res[$t.Id]
        $j = Get-TaggedJson $r.Output "KWSC"
        if (-not $j) {
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $(if ($r.Error) { $r.Error } else { "saida sem linha KWSC" }) })
            continue
        }
        $cor = if ($j.ok) { "Green" } else { "Yellow" }
        Write-Host ("  [{0}] {1}  orfaos={2} removidos={3} restam={4}" -f $t.Hostname, $(if ($j.ok) { "OK" } else { "ATENCAO" }), $j.found, $j.removed, $j.left) -ForegroundColor $cor
        if ($j.kept) { Write-Host "     mantido  : $($j.kept)" }
        if ($j.backup) { Write-Host "     removido : $($j.backup)" }
        if ($j.regExport) { Write-Host "     reg      : $($j.regExport)" }
        Write-Host "     firewall de terceiro agora: $($j.fw3p)  (precisa 'nao' pro FirewallOn aceitar)"
        if ($j.err) { Write-Host "     erro     : $($j.err)" -ForegroundColor Red }
        if ($j.etapa -ne "fim") { Write-Host "     PARCIAL  : parou na etapa '$($j.etapa)'" -ForegroundColor Yellow }
        if (-not $j.ok) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = $(if ($j.err) { $j.err } elseif ($j.left) { "restam $($j.left) registro(s) orfao(s)" } else { "firewall de terceiro ainda registrado: $($j.fw3p) (FirewallOn recusaria)" }) }) }
    }
    Write-DecisionLog "remove registro orfao do Kaspersky (exe inexistente) de root/SecurityCenter2 FirewallProduct; o que saiu em ProgramData\IPBanSaaS\wsc-kaspersky-removido-*.json + reg export do Provider"
    Show-Pending
    return
}

# --- Inventory --------------------------------------------------------------
if ($Action -eq "Inventory") {
    $inv = @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{}
$fw = $null
try { $fw = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop) } catch { $fw = @(Get-NetFirewallProfile) }
foreach ($p in $fw) { $r["fw" + $p.Name] = ("$($p.Enabled)" -eq "True") }
__FW3P__
$r.fw3p = if ($fw3pErr) { "erro: $fw3pErr" } elseif ($fw3p.Count) { $fw3p -join "; " } else { "nao" }
$c = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
if ($c) { $r.freeGB = [math]::Round($c.FreeSpace / 1GB, 2) }
$cs = Get-CimInstance Win32_ComputerSystem
if ($cs) { $r.ramGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) }
$os = Get-CimInstance Win32_OperatingSystem
if ($os) { $r.windows = "$($os.Caption) $($os.Version)" }
$ib = @()
$s = Get-Service IPBan; if ($s) { $ib += "servico:$($s.Status)" }
if (Get-Process -Name "DigitalRuby.IPBan") { $ib += "processo" }
if (Test-Path "C:\IPBan\DigitalRuby.IPBan.exe") { $ib += "C:\IPBan" }
$r.ipban = if ($ib) { $ib -join "+" } else { "nao" }
$cp = @()
$s = Get-Service IPBanCompanion; if ($s) { $cp += "servico:$($s.Status)" }
if (Get-Process -Name "CompanionAgent") { $cp += "processo" }
$r.companion = if ($cp) { $cp -join "+" } else { "nao" }
$rg = @()
$s = @(Get-Service -Name "*rdpguard*"); if ($s.Count) { $rg += "servico:$($s[0].Status)" }
if (Get-Process -Name "*rdpguard*") { $rg += "processo" }
foreach ($d in @("$env:ProgramFiles\RdpGuard", "${env:ProgramFiles(x86)}\RdpGuard")) { if (Test-Path $d) { $rg += $d } }
$r.rdpguard = if ($rg) { $rg -join "+" } else { "nao" }
# Porta RDP real: o NAT do Escritorio Central publica RDP em portas 456xx (nao 3389)
$deny = $null
foreach ($k in "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services", "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server") {
    $v = (Get-ItemProperty $k).fDenyTSConnections
    if ($null -ne $v) { $deny = [int]$v; break }
}
$r.rdpOn = if ($null -eq $deny) { $null } else { $deny -eq 0 }
$rp = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"
$r.rdpPort = if ($rp -and $rp.PortNumber) { [int]$rp.PortNumber } else { $null }
if (Get-Command Get-NetTCPConnection) {
    $ls = @(Get-NetTCPConnection -State Listen | ForEach-Object { [int]$_.LocalPort })
    $r.rdp3389 = ($ls -contains 3389)
    $r.rdpListen = if ($r.rdpPort) { $ls -contains $r.rdpPort } else { $null }
    $r.ipv4 = (@(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } | ForEach-Object { $_.IPAddress }) -join " ")
} else { $r.rdp3389 = $null; $r.rdpListen = $null; $r.ipv4 = "erro: sem NetTCPIP" }
"INV " + ($r | ConvertTo-Json -Compress)
'@
    $res = Invoke-RemoteMany $targets $inv.Replace("__FW3P__", $Fw3pSnippet) $Throttle
    $rows = New-Object System.Collections.ArrayList
    foreach ($t in $targets) {
        $r = $res[$t.Id]
        $j = Get-TaggedJson $r.Output "INV"
        $why = @()
        if (-not $j) {
            $why += $(if ($r.Error) { $r.Error } else { "saida sem linha INV" })
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $why[0] })
        } else {
            $off = @(foreach ($p in "Domain", "Private", "Public") { if ($j."fw$p" -ne $true) { $p } })
            if ($off.Count -gt 0) { $why += "firewall desligado: $($off -join ',')" }
            if (-not $j.fw3p) { $why += "firewall de terceiro: sem dado (agent antigo?)" }
            elseif ("$($j.fw3p)" -like "erro:*") { $why += "firewall de terceiro: nao verificado ($($j.fw3p))" }
            elseif ($j.fw3p -ne "nao") { $why += "firewall de terceiro: $($j.fw3p) (FirewallOn recusa)" }
            if ($null -eq $j.freeGB -or [double]$j.freeGB -lt 1) { $why += "disco C: < 1 GB" }
        }
        [void]$rows.Add([pscustomobject]@{
            Hostname = $t.Hostname; Location = $t.Location; StoreKey = $t.StoreKey; Id = $t.Id; Status = $t.Status
            Respondeu = [bool]$j
            FwDomain = $j.fwDomain; FwPrivate = $j.fwPrivate; FwPublic = $j.fwPublic; FwTerceiro = $j.fw3p
            FreeGB_C = $j.freeGB; RamGB = $j.ramGB; Windows = $j.windows
            IPBan = $j.ipban; Companion = $j.companion; RDPGuard = $j.rdpguard; Rdp3389 = $j.rdp3389
            RdpOn = $j.rdpOn; RdpPort = $j.rdpPort; RdpListen = $j.rdpListen; IPv4 = $j.ipv4
            Apto = $(if ($j -and $why.Count -eq 0) { "sim" } elseif ($j) { "NAO" } else { "sem dados" })
            Motivo = ($why -join "; ")
        })
    }
    foreach ($p in $pending) {
        if ($rows | Where-Object { $_.Id -eq $p.M.Id }) { continue }
        [void]$rows.Add([pscustomobject]@{
            Hostname = $p.M.Hostname; Location = $p.M.Location; StoreKey = $p.M.StoreKey; Id = $p.M.Id; Status = $p.M.Status
            Respondeu = $false; FwDomain = $null; FwPrivate = $null; FwPublic = $null; FwTerceiro = $null; FreeGB_C = $null; RamGB = $null; Windows = $null
            IPBan = $null; Companion = $null; RDPGuard = $null; Rdp3389 = $null
            RdpOn = $null; RdpPort = $null; RdpListen = $null; IPv4 = $null; Apto = "pendente"; Motivo = $p.Why
        })
    }
    $csv = if ($InventoryOut) { $InventoryOut } else { Join-Path $PSScriptRoot ("inventory-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss")) }
    $rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    Write-Section "Inventario: $csv"
    $rows | Where-Object { $_.Respondeu } | Format-Table Hostname, StoreKey, FwDomain, FwPrivate, FwPublic, FwTerceiro, FreeGB_C, RamGB, IPBan, RDPGuard, RdpPort, RdpListen, Apto -AutoSize | Out-String -Width 280 | Write-Host
    $bad = @($rows | Where-Object { $_.Apto -eq "NAO" })
    Write-Section "NAO aptos ($($bad.Count))"
    $bad | ForEach-Object { Write-Host ("  - {0} ({1}): {2}" -f $_.Hostname, $_.StoreKey, $_.Motivo) -ForegroundColor Red }
    $rg = @($rows | Where-Object { $_.RDPGuard -and $_.RDPGuard -ne "nao" })
    if ($rg.Count -gt 0) { Write-Host "com RDPGuard (avaliar conflito antes de instalar): $(($rg | ForEach-Object { $_.Hostname }) -join ', ')" -ForegroundColor Yellow }
    $f3 = @($rows | Where-Object { $_.Respondeu -and $_.FwTerceiro -ne "nao" })
    if ($f3.Count -gt 0) {
        Write-Host "firewall de terceiro registrado ou nao verificado ($($f3.Count)) -- FirewallOn recusa; com [on] o IPBan (regras do Windows) tende a nao ter efeito:" -ForegroundColor Yellow
        $f3 | Group-Object FwTerceiro | ForEach-Object { Write-Host ("  {0} ({1}): {2}" -f $_.Name, $_.Count, (($_.Group | ForEach-Object { $_.Hostname }) -join ', ')) -ForegroundColor Yellow }
    }
    $rdp = @($rows | Where-Object { $_.RdpListen -eq $true })
    Write-Host ("RDP escutando na porta configurada ({0}): {1}" -f $rdp.Count, (($rdp | ForEach-Object { "$($_.Hostname):$($_.RdpPort)[$($_.Apto)]" }) -join ', '))
    $rdpDead = @($rows | Where-Object { $_.RdpOn -eq $true -and $_.RdpListen -ne $true })
    if ($rdpDead.Count -gt 0) { Write-Host ("RDP ligado mas sem escuta na porta ({0}): {1}" -f $rdpDead.Count, (($rdpDead | ForEach-Object { "$($_.Hostname):$($_.RdpPort)" }) -join ', ')) }
    Show-Pending
    return
}

# --- Install / Uninstall ----------------------------------------------------
foreach ($f in @($installer) + $(if ($Action -eq "Install") { @($pkgIpBan, $pkgComp) } else { @() })) {
    if (-not (Test-Path -LiteralPath $f)) { throw "arquivo nao encontrado: $f (rode deploy\build-packages.ps1)" }
}

$ProbeScript = @'
$ErrorActionPreference = "SilentlyContinue"
$r = [ordered]@{ companion = $null; token = $false; taskRunning = $false }
$exe = (Get-CimInstance Win32_Process -Filter "Name='CompanionAgent.exe'" | Where-Object { $_.ExecutablePath } | Select-Object -First 1).ExecutablePath
if (-not $exe) { $svc = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanion'"; if ($svc) { $exe = $svc.PathName -replace '^"([^"]+)".*$', '$1' } }
# Mesma ordem do instalador: -CompanionDir (so ele) ou os dois caminhos padrao
$cands = @(if ('__COMPANION_DIR__') { '__COMPANION_DIR__' } else { "C:\IPBan\CompanionAgent", "C:\CompanionAgent" })
if (-not $exe) { foreach ($d in $cands) { if (Test-Path (Join-Path $d "CompanionAgent.exe")) { $exe = Join-Path $d "CompanionAgent.exe"; break } } }
if ($exe) {
    $r.companion = $exe
    $cfg = Join-Path (Split-Path $exe) "appsettings.json"
    if (Test-Path $cfg) {
        $cj = Get-Content $cfg -Raw | ConvertFrom-Json
        $t = $cj.CompanionAgent.ApiToken; if ("$t".Trim()) { $r.token = $true }
        $r.central = "$($cj.CompanionAgent.CentralServerBaseUrl)".Trim().TrimEnd('/')
    }
    if (-not $r.token -and [Environment]::GetEnvironmentVariable("COMPANIONAGENT_APITOKEN", "Machine")) { $r.token = $true }
}
$tk = Get-ScheduledTask -TaskName "IPBanSaaS-InstallServices"
if ($tk -and $tk.State -eq "Running") { $r.taskRunning = $true }
$r.svcOk = ("$((Get-Service -Name IPBan).Status)" -eq "Running") -and ("$((Get-Service -Name IPBanCompanion).Status)" -eq "Running")
"PRB " + ($r | ConvertTo-Json -Compress)
'@.Replace("__COMPANION_DIR__", "$CompanionDir")

# Remoto: pasta de trabalho nova e fechada, baixa o instalador e as entradas,
# confere SHA256 e agenda como SYSTEM. Retorna na hora.
$RemoteTemplate = @'
$ErrorActionPreference = "Stop"
$d = $null; $started = $false
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = "SilentlyContinue"
    $name = "IPBanSaaS-InstallServices"
    $tk = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($tk -and $tk.State -eq "Running") { throw "instalacao anterior ainda rodando -- use -Action Status" }
    $sidSys = "S-1-5-18"; $sidAdm = "S-1-5-32-544"
    $tmpRoot = Join-Path $env:SystemRoot "Temp"
    # Pastas de execucoes anteriores: so as nossas (dono Administradores, sem link).
    Get-ChildItem -LiteralPath $tmpRoot -Directory -Filter "ipban-install-*" -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            if ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
            if ((Get-Acl -LiteralPath $_.FullName).GetOwner([Security.Principal.SecurityIdentifier]).Value -eq $sidAdm) {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force
            }
        } catch { }
    }
    # Pasta nova, nome imprevisivel; ACL fechada ANTES de gravar qualquer arquivo.
    $d = Join-Path $tmpRoot ("ipban-install-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $d | Out-Null
    $o = & icacls.exe $d /inheritance:r /grant:r "*${sidSys}:(OI)(CI)F" "*${sidAdm}:(OI)(CI)F" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls (ACL) da pasta de trabalho falhou: $o" }
    $o = & icacls.exe $d /setowner "*$sidAdm" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls (dono) da pasta de trabalho falhou: $o" }
    if ((Get-Item -LiteralPath $d -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "pasta de trabalho e um link" }
    if (@(Get-ChildItem -LiteralPath $d -Force).Count -gt 0) { throw "pasta de trabalho nao esta vazia" }
    $acl = Get-Acl -LiteralPath $d
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $sidAdm) { throw "dono da pasta de trabalho nao e Administradores" }
    foreach ($a in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($a.IdentityReference.Value -ne $sidSys -and $a.IdentityReference.Value -ne $sidAdm) { throw "ACL inesperada na pasta de trabalho: $($a.IdentityReference.Value)" }
    }
    $ps1 = Join-Path $d "install-services.ps1"
    Invoke-WebRequest -Uri '__SCRIPT_URL__' -OutFile $ps1 -UseBasicParsing -TimeoutSec 30
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action __ACTION__' -f $ps1
    $u = '__IPBAN_URL__'
    if ($u) { $f = Join-Path $d "ipban-zip-url.txt"; Set-Content -LiteralPath $f -Value @($u, '__IPBAN_SHA__') -Encoding ASCII; $arg += ' -IpBanZipUrlFile "{0}"' -f $f }
    $u = '__COMP_URL__'
    if ($u) { $f = Join-Path $d "companion-zip-url.txt"; Set-Content -LiteralPath $f -Value @($u, '__COMP_SHA__') -Encoding ASCII; $arg += ' -CompanionZipUrlFile "{0}"' -f $f }
    $u = '__ENROLL_URL__'
    if ($u) {
        $f = Join-Path $d "enroll.json"
        Invoke-WebRequest -Uri $u -OutFile $f -UseBasicParsing -TimeoutSec 30
        if ((Get-Item -LiteralPath $f).Length -lt 20) { throw "cadastro baixado vazio" }
        "ENROLL_DOWNLOADED"
        $arg += ' -EnrollFile "{0}"' -f $f
    }
    $cd = '__COMPANION_DIR__'
    if ($cd) { $arg += ' -CompanionDir "{0}"' -f $cd }
    if ((Get-FileHash -LiteralPath $ps1 -Algorithm SHA256).Hash -ne '__SCRIPT_SHA__') { throw "SHA256 do install-services.ps1 nao confere" }
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    $act = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg -WorkingDirectory $d
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $name -Action $act -Settings $set -User "SYSTEM" -RunLevel Highest -Force | Out-Null
    Start-ScheduledTask -TaskName $name
    $started = $true
    "OK tarefa $name (__ACTION__) disparada como SYSTEM -- acompanhar com -Action Status"
} catch {
    # Nada agendado: a pasta (com o cadastro, se baixado) sai daqui
    if (-not $started -and $d -and (Test-Path -LiteralPath $d)) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    "ERRO: $($_.Exception.Message)"
}
'@

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$runId = [guid]::NewGuid().ToString("N").Substring(0, 8)
$accountKey = $null
$tenantKey = $null
$enrollBlobs = New-Object System.Collections.ArrayList
$rows = New-Object System.Collections.ArrayList

function Get-BlobSas([string]$name, [string]$perm, [string]$expiry) {
    $sas = az storage blob generate-sas --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name --permissions $perm --expiry $expiry --https-only -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $sas) { throw "generate-sas de $name falhou" }
    return "https://$StorageAccount.blob.core.windows.net/$Container/$name" + "?" + $sas
}
function Send-Blob([string]$file, [string]$name) {
    az storage blob upload --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name --file $file --overwrite true | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "upload de $name falhou" }
    return Get-BlobSas $name "r" $script:expiry
}
# Conteudo sensivel: PUT direto com SAS de escrita curta -- nunca em disco nem na
# linha de comando do az.
function Send-SecretBlob([string]$text, [string]$name) {
    $w = (Get-Date).ToUniversalTime().AddMinutes(15).ToString("yyyy-MM-ddTHH:mmZ")
    $wUrl = Get-BlobSas $name "cw" $w
    Invoke-RestMethod -Method Put -Uri $wUrl -Headers @{ "x-ms-blob-type" = "BlockBlob" } `
        -ContentType "application/json" -Body ([Text.Encoding]::UTF8.GetBytes($text)) -TimeoutSec 30 | Out-Null
    return Get-BlobSas $name "r" $script:expiry
}
function Remove-Blob([string]$name) {
    $ex = az storage blob exists --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name --query exists -o tsv
    if ($LASTEXITCODE -eq 0 -and "$ex".Trim() -eq "false") { return $true }
    az storage blob delete --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name | Out-Null
    return ($LASTEXITCODE -eq 0)
}

try {
    # Sondagem (so Install): quem ja tem token nao e recadastrado sem -Reenroll
    $probe = @{}
    $work = @()
    if ($Action -eq "Install") {
        $skipInst = @()
        Write-Section "Sondagem ($($targets.Count))"
        $pr = Invoke-RemoteMany $targets $ProbeScript $Throttle
        foreach ($t in $targets) {
            $j = Get-TaggedJson $pr[$t.Id].Output "PRB"
            if (-not $j) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = "sondagem: $(if ($pr[$t.Id].Error) { $pr[$t.Id].Error } else { 'saida sem linha PRB' })" }); continue }
            if ($j.taskRunning) { [void]$pending.Add([pscustomobject]@{ M = $t; Why = "instalacao anterior ainda rodando" }); continue }
            # So pula se tem token, servicos rodando E aponta pra este central (URL velha = reinstala)
            if ($SkipInstalled -and -not $Reenroll -and $j.token -and $j.svcOk -and "$($j.central)" -eq $CentralBaseUrl.TrimEnd('/')) { $skipInst += $t.Hostname; continue }
            $probe[$t.Id] = $j
            $work += $t
            Write-Host ("  {0,-22} companion={1} token={2} -> {3}" -f $t.Hostname, $(if ($j.companion) { $j.companion } else { "nao" }), $j.token,
                $(if (-not $j.token -or $Reenroll) { "cadastrar" } else { "mantem token" }))
        }
        if ($skipInst.Count) { Write-Host "ja instalado, pulado (-SkipInstalled) ($($skipInst.Count)): $($skipInst -join ', ')" -ForegroundColor DarkGray }
    } else { $work = $targets }
    if ($work.Count -eq 0) { Write-Host "nenhum alvo para disparar" -ForegroundColor Yellow; Show-Pending; return }

    $needEnroll = @($work | Where-Object { $Action -eq "Install" -and ($Reenroll -or -not $probe[$_.Id].token) })
    if ($needEnroll.Count -gt 0) {
        $tenantKey = Get-TenantKey
    }

    # Uploads compartilhados (SAS leitura 2h)
    $accountKey = az storage account keys list --account-name $StorageAccount --query "[0].value" -o tsv
    if (-not $accountKey) { throw "az CLI sem acesso ao storage (rode 'az login' e tente de novo)" }
    $script:expiry = (Get-Date).ToUniversalTime().AddHours(2).ToString("yyyy-MM-ddTHH:mmZ")
    $scriptSha = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash
    $scriptUrl = Send-Blob $installer "ipban-install-services-$stamp-$runId.ps1"
    $ipUrl = ""; $ipSha = ""; $cUrl = ""; $cSha = ""
    if ($Action -eq "Install") {
        $ipSha = (Get-FileHash -LiteralPath $pkgIpBan -Algorithm SHA256).Hash
        $cSha = (Get-FileHash -LiteralPath $pkgComp -Algorithm SHA256).Hash
        Write-Host "ipban-svc.zip sha256=$ipSha | companionagent-svc.zip sha256=$cSha"
        $ipUrl = Send-Blob $pkgIpBan "ipban-svc-$stamp-$runId.zip"
        $cUrl = Send-Blob $pkgComp "ipban-companion-svc-$stamp-$runId.zip"
    }
    Write-Host "upload OK (SAS expira em 2h)" -ForegroundColor Green

    foreach ($t in $work) {
        Write-Section "$($t.Hostname) ($($t.Location)) loja=$($t.StoreKey)"
        $enrollUrl = ""; $enrollBlob = $null
        # Maquina que ja tinha token: o cadastro gira o token e o antigo deixa de
        # valer no central. Se o novo nao chegar, so -Reenroll conserta (sem ele a
        # sondagem ve token=true e mantem o antigo, morto).
        $rotating = $Action -eq "Install" -and $probe[$t.Id] -and $probe[$t.Id].token
        $redo = if ($rotating) { "rodar de novo com -Reenroll" } else { "rodar de novo" }
        if ($needEnroll -contains $t) {
            $resp = $null
            try {
                $body = @{ externalId = $t.Id; hostname = $t.Hostname } | ConvertTo-Json -Compress
                $resp = Invoke-RestMethod -Method Post -Uri "$CentralBaseUrl/api/sites/$($t.StoreKey)/machines" `
                    -Headers @{ Authorization = "Bearer $tenantKey" } -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20
            } catch {
                $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { "sem resposta" }
                Write-Host "  cadastro no central falhou (HTTP $code) -- maquina pulada" -ForegroundColor Red
                [void]$rows.Add([pscustomobject]@{ Hostname = $t.Hostname; Loja = $t.StoreKey; Cadastro = "FALHOU ($code)"; Disparo = "-" })
                # Sem resposta o central pode ter girado o token mesmo assim
                [void]$pending.Add([pscustomobject]@{ M = $t; Why = "cadastro no central falhou (HTTP $code): $redo" })
                continue
            }
            if (-not $resp -or "$($resp.token)" -notmatch '^ipbm_[A-Za-z0-9_-]+$' -or "$($resp.externalId)" -ne $t.Id) {
                $resp = $null
                Write-Host "  resposta do cadastro inesperada (sem token valido ou externalId diferente) -- maquina pulada" -ForegroundColor Red
                [void]$rows.Add([pscustomobject]@{ Hostname = $t.Hostname; Loja = $t.StoreKey; Cadastro = "resposta invalida"; Disparo = "-" })
                [void]$pending.Add([pscustomobject]@{ M = $t; Why = "resposta do cadastro no central invalida: $redo" })
                continue
            }
            $enrollBlob = "ipban-enroll-$([guid]::NewGuid().ToString('N')).json"
            [void]$enrollBlobs.Add($enrollBlob)
            $json = @{ centralUrl = $CentralBaseUrl; token = [string]$resp.token } | ConvertTo-Json -Compress
            $resp = $null
            try { $enrollUrl = Send-SecretBlob $json $enrollBlob }
            catch {
                Write-Host "  falha ao gravar o blob do cadastro ($($_.Exception.Message)) -- maquina pulada" -ForegroundColor Red
                [void]$rows.Add([pscustomobject]@{ Hostname = $t.Hostname; Loja = $t.StoreKey; Cadastro = "blob falhou"; Disparo = "-" })
                $why = if ($rotating) { "token girado e nao entregue (blob do cadastro falhou): rodar de novo com -Reenroll" } else { "cadastrado no central sem entrega (blob do cadastro falhou): rodar de novo" }
                [void]$pending.Add([pscustomobject]@{ M = $t; Why = $why })
                continue
            } finally { $json = $null }
            Write-Host "  cadastrado no central (machineId gravado no central; token so no blob da maquina)"
        }
        $remote = $RemoteTemplate.Replace("__SCRIPT_URL__", $scriptUrl).Replace("__SCRIPT_SHA__", $scriptSha).
            Replace("__IPBAN_URL__", $ipUrl).Replace("__IPBAN_SHA__", $ipSha).
            Replace("__COMP_URL__", $cUrl).Replace("__COMP_SHA__", $cSha).
            Replace("__ENROLL_URL__", $enrollUrl).Replace("__COMPANION_DIR__", "$CompanionDir").
            Replace("__ACTION__", $Action)
        $r = (Invoke-RemoteMany @($t) $remote 1)[$t.Id]
        if ($r.Output) { Write-Host $r.Output }
        if ($r.Error) { Write-Host "  $($r.Error)" -ForegroundColor Yellow }
        if ($enrollBlob -and $r.Output -and $r.Output -match "ENROLL_DOWNLOADED") {
            if (Remove-Blob $enrollBlob) { $enrollBlobs.Remove($enrollBlob) }
        }
        $disp = if ($r.Output -match "(?m)^OK tarefa") { "OK" } elseif ($r.Output -match "(?m)^ERRO: (.*)$") { "ERRO: $($Matches[1].Trim())" } elseif ($r.NoResponse) { "sem resposta" } else { "?" }
        if ($enrollBlob -and $disp -ne "OK") {
            # Cadastro feito no central mas a tarefa nao confirmou: o token novo pode
            # nunca chegar na maquina (blob nao baixado, SHA, tarefa, timeout, ERRO).
            $why = if ($rotating) { "token girado e nao entregue: rodar de novo com -Reenroll" } else { "cadastrado no central sem entrega: rodar de novo" }
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = "$why (disparo: $disp)" })
        } elseif ($disp -ne "OK") {
            $why = if ($r.NoResponse) { "disparo sem resposta -- conferir com -Action Status" } else { "disparo nao confirmado ($disp)" }
            [void]$pending.Add([pscustomobject]@{ M = $t; Why = $why })
        }
        [void]$rows.Add([pscustomobject]@{ Hostname = $t.Hostname; Loja = $t.StoreKey; Cadastro = $(if ($enrollBlob) { "novo" } elseif ($Action -eq "Install") { "mantido" } else { "-" }); Disparo = $disp })
    }
} finally {
    $tenantKey = $null
    foreach ($b in @($enrollBlobs)) {
        if ($accountKey -and (Remove-Blob $b)) { Write-Host "blob de cadastro $b apagado" }
        else { Write-Host "ATENCAO: nao consegui apagar o blob $b (contem token) -- apague em $StorageAccount/$Container" -ForegroundColor Red }
    }
    $accountKey = $null
}

Write-Section "Resumo $Action"
$rows | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
if ($rows.Count -gt 0) {
    Write-DecisionLog $(if ($Action -eq "Install") { "IPBan+IPBanCompanion como servico via tarefa SYSTEM (blob+run_powershell), cadastro no central" } else { "remove IPBan+IPBanCompanion via tarefa SYSTEM (blob+run_powershell)" })
}
Show-Pending
Write-Host "Em ~1-2 min: .\dispatch-install-services.ps1 <mesma selecao> -Action Status" -ForegroundColor Cyan
