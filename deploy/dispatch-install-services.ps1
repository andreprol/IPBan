<#
.SYNOPSIS
    Dispara install-services.ps1 numa maquina da frota, 100% em segundo plano.

.DESCRIPTION
    Roda no PC do Andre (nao na maquina alvo). Fluxo:
      Install:
        1. Zipa o publish self-contained do CompanionAgent (sem appsettings.json --
           a maquina mantem o dela, com ApiToken/URL).
        2. Sobe install-services.ps1 + zip pro Blob (dtmanagerdr/deploy), SAS de 2h.
        3. Via canal run_powershell do Delirio Manager (POST /api/machines/:id/run,
           X-Admin-Secret), a maquina baixa o script e registra uma tarefa agendada
           one-shot como SYSTEM que roda a instalacao. O comando volta em segundos:
           o canal mata o PowerShell em 30s, a tarefa agendada nao depende dele.
           Nada aparece na tela do usuario (sem janela, sem reboot, sem logoff).
      Status:
        Le o final de C:\IPBan\install-services.log + estado dos 2 servicos.

    Precisa rodar no terminal do Andre: o hook de seguranca bloqueia o Claude Code
    de ler .secrets\admin-secret.txt e chamar a API do Delirio Manager.

.EXAMPLE
    .\dispatch-install-services.ps1 -Hostname "BRUNO"
    .\dispatch-install-services.ps1 -Hostname "BRUNO" -Action Status
#>
param(
    [Parameter(Mandatory)][string]$Hostname,
    [ValidateSet("Install", "Status", "SetCentralUrl")][string]$Action = "Install",
    # SetCentralUrl: troca o CentralServerBaseUrl do appsettings.json do Companion e reinicia o servico
    [ValidatePattern('^https://[A-Za-z0-9.-]+$')][string]$CentralUrl,
    # Pasta do CompanionAgent NA MAQUINA ALVO, quando ele nao esta rodando (sem
    # processo o instalador nao descobre sozinho). Bruno: C:\CompanionAgent.
    [ValidatePattern('^[A-Za-z]:\\[^"%&]*$')][string]$CompanionDir,
    [string]$CompanionPublishDir = (Join-Path $PSScriptRoot "..\publish\companionagent-svc"),
    [string]$ServidorURL = "https://dt-manager.brazilsouth.cloudapp.azure.com",
    [string]$StorageAccount = "dtmanagerdr",
    [string]$Container = "deploy",
    [string]$AdminSecretPath = "F:\RichClub\.secrets\admin-secret.txt"
)

$ErrorActionPreference = "Stop"

# 1. Maquina alvo: regex sobre hostname, tem que bater em exatamente 1
$machines = Invoke-RestMethod -Uri "$ServidorURL/api/machines" -TimeoutSec 15
$targets = @($machines | Where-Object { $_.hostname -match $Hostname })
if ($targets.Count -ne 1) {
    $targets | ForEach-Object { Write-Host "  - $($_.hostname) ($($_.location)) $($_.status)" }
    throw "-Hostname '$Hostname' bateu em $($targets.Count) maquinas; precisa ser exatamente 1"
}
$t = $targets[0]
Write-Host "Alvo: $($t.hostname) ($($t.location)) [$($t.id)] status=$($t.status)" -ForegroundColor Cyan
if ($t.status -ne "online") { throw "maquina nao esta online" }

# Arquivo tem cabecalho ("adminSecret" + linha de "----") antes do valor: mesma
# leitura dos scripts do Delirio Manager (deploy/push-agent-to-machines.ps1).
$adminSecret = (Get-Content $AdminSecretPath | Where-Object { $_ -and $_ -notmatch '^-+$' -and $_ -ne 'adminSecret' } | Select-Object -First 1).Trim()

function Invoke-Remote([string]$script) {
    # Base64 evita problema de aspas/$ no JSON -> agent -> powershell -Command
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script))
    $cmd = '$b="{0}";$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b));Invoke-Expression $s' -f $b64
    $body = @{ script = $cmd } | ConvertTo-Json
    $job = Start-Job -ScriptBlock {
        param($uri, $secret, $body)
        Invoke-RestMethod -Uri $uri -Method Post -Headers @{ "X-Admin-Secret" = $secret } `
            -ContentType "application/json" -Body $body -TimeoutSec 60
    } -ArgumentList "$ServidorURL/api/machines/$($t.id)/run", $adminSecret, $body
    if (Wait-Job $job -Timeout 45) {
        $resp = Receive-Job $job
        Write-Host $resp.output
    } else {
        Stop-Job $job
        Write-Host "sem resposta em 45s (nao e necessariamente falha) -- rode -Action Status em 1-2 min" -ForegroundColor Yellow
    }
    Remove-Job $job -Force
}

if ($Action -eq "SetCentralUrl") {
    if (-not $CentralUrl) { throw "-CentralUrl obrigatorio com -Action SetCentralUrl" }
    Invoke-Remote (@'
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
    return
}

if ($Action -eq "Status") {
    Invoke-Remote @'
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
    return
}

# 2. Pacote do CompanionAgent
$exe = Join-Path $CompanionPublishDir "CompanionAgent.exe"
if (-not (Test-Path $exe)) {
    throw "publish nao encontrado em $CompanionPublishDir -- rode: dotnet publish CompanionAgent -c Release -r win-x64 --self-contained true -o publish\companionagent-svc"
}
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$zip = Join-Path $env:TEMP "companion-svc-$stamp.zip"
$files = Get-ChildItem -Path $CompanionPublishDir -File | Where-Object { $_.Name -ne "appsettings.json" }
Compress-Archive -Path $files.FullName -DestinationPath $zip -Force
$zipSha = (Get-FileHash -Path $zip -Algorithm SHA256).Hash
Write-Host "zip: $zip ($([math]::Round((Get-Item $zip).Length/1MB,1)) MB)"

# 3. Upload pro Blob + SAS 2h (mesmo padrao do push-agent-to-machines.ps1)
$accountKey = az storage account keys list --account-name $StorageAccount --query "[0].value" -o tsv
if (-not $accountKey) { throw "az CLI sem acesso ao storage (rode 'az login' e tente de novo)" }
$expiry = (Get-Date).ToUniversalTime().AddHours(2).ToString("yyyy-MM-ddTHH:mmZ")
function Send-Blob([string]$file, [string]$name) {
    az storage blob upload --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name --file $file --overwrite true | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "upload de $name falhou" }
    $sas = az storage blob generate-sas --account-name $StorageAccount --account-key $accountKey `
        --container-name $Container --name $name --permissions r --expiry $expiry --https-only -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $sas) { throw "generate-sas de $name falhou" }
    return "https://$StorageAccount.blob.core.windows.net/$Container/$name" + "?" + $sas
}
$scriptSha = (Get-FileHash -Path (Join-Path $PSScriptRoot "install-services.ps1") -Algorithm SHA256).Hash
$scriptUrl = Send-Blob (Join-Path $PSScriptRoot "install-services.ps1") "ipban-install-services-$stamp.ps1"
$zipUrl = Send-Blob $zip "ipban-companion-svc-$stamp.zip"
Write-Host "upload OK (SAS expira em 2h)" -ForegroundColor Green

# 4. Remoto: baixa o script e agenda como SYSTEM, retorna na hora
$remote = @'
$ErrorActionPreference = "Stop"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = "SilentlyContinue"
    $name = "IPBanSaaS-InstallServices"
    $tk = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($tk -and $tk.State -eq "Running") { throw "instalacao anterior ainda rodando -- use -Action Status" }
    New-Item -ItemType Directory -Path "C:\IPBan" -Force | Out-Null
    # ACL ANTES de gravar o que a tarefa SYSTEM vai executar/ler (raiz de C:\
    # herda escrita pra Authenticated Users). SIDs: SYSTEM, Administradores, Usuarios.
    $acl = & icacls.exe "C:\IPBan" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls C:\IPBan falhou: $acl" }
    $ps1 = "C:\IPBan\install-services.ps1"
    $urlFile = "C:\IPBan\companion-zip-url.txt"
    Set-Content -Path $urlFile -Value @("__ZIP_URL__", "__ZIP_SHA__") -Encoding ASCII
    Invoke-WebRequest -Uri "__SCRIPT_URL__" -OutFile $ps1 -UseBasicParsing -TimeoutSec 20
    if ((Get-FileHash -Path $ps1 -Algorithm SHA256).Hash -ne "__SCRIPT_SHA__") { Remove-Item $ps1 -Force; throw "SHA256 do install-services.ps1 nao confere" }
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -CompanionZipUrlFile "{1}"' -f $ps1, $urlFile
    $compDir = "__COMPANION_DIR__"
    if ($compDir) { $arg += ' -CompanionDir "{0}"' -f $compDir }
    $act = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $name -Action $act -Settings $set -User "SYSTEM" -RunLevel Highest -Force | Out-Null
    Start-ScheduledTask -TaskName $name
    "OK tarefa $name disparada como SYSTEM -- acompanhar com -Action Status"
} catch {
    "ERRO: $($_.Exception.Message)"
}
'@.Replace("__SCRIPT_URL__", $scriptUrl).Replace("__ZIP_URL__", $zipUrl).Replace("__ZIP_SHA__", $zipSha).Replace("__SCRIPT_SHA__", $scriptSha).Replace("__COMPANION_DIR__", "$CompanionDir")

Invoke-Remote $remote

$logLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm')] MEDIUM | dispatch-install-services.ps1 -Hostname $($t.hostname) | razao: registra IPBan+IPBanCompanion como servico via tarefa SYSTEM (blob+run_powershell)"
Add-Content -Path (Join-Path $PSScriptRoot "..\.claude\decision.log") -Value $logLine
Write-Host "Em ~1-2 min: .\dispatch-install-services.ps1 -Hostname '$Hostname' -Action Status" -ForegroundColor Cyan
