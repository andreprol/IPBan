<#
.SYNOPSIS
    Registra IPBan e CompanionAgent como Servicos do Windows, sem interacao na tela.

.DESCRIPTION
    Pendencia 5 (07/12/2026): na maquina do Bruno os dois rodavam como processo
    solto (Start-Process) e o IPBan parou sozinho em 06/12 ao fechar uma janela.
    Este script:
      1. Acha os exes em execucao (ou usa os caminhos padrao).
      2. Endurece a ACL das pastas (servico roda como SYSTEM: usuario comum com
         escrita na pasta viraria SYSTEM trocando o exe).
      3. (Opcional) Valida o pacote novo do CompanionAgent (SHA256, self-contained).
      4. Cria/atualiza os servicos "IPBan" e "IPBanCompanion" (start=auto,
         LocalSystem, restart automatico em falha) e troca os binarios do
         Companion PRESERVANDO o appsettings.json da maquina (ApiToken/URL).
      5. Confirma que os dois continuam de pe, com o MESMO PID, apos N segundos.
      6. Em falha: rollback. Prioridade absoluta = IPBan rodando no final
         (servico saudavel e mantido; senao processo solto relancado). Companion
         volta ao binario/estado anterior em bloco separado -- uma falha la
         nunca impede a recuperacao do IPBan.

    Escrito pra rodar como SYSTEM via tarefa agendada (ver
    dispatch-install-services.ps1), porque o canal run_powershell do Delirio
    Manager mata o PowerShell em 30s. Resultado vai pra $LogPath; a ultima linha
    e "RESULT: OK" ou "RESULT: FAIL <motivo>".

    ASCII puro de proposito: PowerShell 5.1 le .ps1 sem BOM como ANSI.

.EXAMPLE
    .\install-services.ps1 -CompanionZipPath C:\IPBan\companion-svc.zip
#>
param(
    [string]$IpBanDir = "C:\IPBan",
    [string]$CompanionDir,
    [string]$CompanionZipUrl,
    [string]$CompanionZipPath,
    [string]$CompanionZipSha256,
    # URL (linha 1) + SHA256 (linha 2) lidos de arquivo: a URL SAS tem '%' e '&',
    # que nao convem passar como argumento de tarefa agendada (expande %VAR%).
    [string]$CompanionZipUrlFile,
    [string]$LogPath = "C:\IPBan\install-services.log",
    [int]$StabilitySeconds = 20,
    [int]$KeepBackups = 3,
    # So pra teste isolado (ex: simular o IPBan com outro exe service-aware)
    [string]$IpBanServiceName = "IPBan",
    [string]$CompanionServiceName = "IPBanCompanion",
    [string]$IpBanExeName = "DigitalRuby.IPBan.exe"
)

$ErrorActionPreference = "Stop"
$IpBanService = $IpBanServiceName
$CompanionService = $CompanionServiceName
$CompanionExeName = "CompanionAgent.exe"
$SvcTimeout = [TimeSpan]::FromSeconds(30)

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
    # Write-Host, NUNCA Write-Output: Write-Output entra no valor de retorno de
    # qualquer funcao que loga (Start-SvcSafe devolvia [linha, PID] em vez do PID
    # e a checagem de estabilidade falhava -- achado no teste local 14/12).
    Write-Host $line
}

function Get-RunningExePath([string]$exeName) {
    $p = Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath } | Select-Object -First 1
    if ($p) { return $p.ExecutablePath }
    return $null
}

function Get-ProcsByPath([string]$exePath) {
    $name = Split-Path $exePath -Leaf
    return @(Get-CimInstance Win32_Process -Filter "Name='$name'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -eq $exePath })
}

function Get-SvcInfo([string]$name) {
    return Get-CimInstance Win32_Service -Filter "Name='$name'" -ErrorAction SilentlyContinue
}

function Get-ServiceExePath([string]$name) {
    $s = Get-SvcInfo $name
    if (-not $s) { return $null }
    return ($s.PathName -replace '^"([^"]+)".*$', '$1')
}

function Stop-LooseProcess([string]$exePath) {
    foreach ($p in (Get-ProcsByPath $exePath)) {
        Write-Log "parando processo solto $(Split-Path $exePath -Leaf) (PID $($p.ProcessId))"
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    # Windows so libera o exe depois que o processo some de verdade
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if ((Get-ProcsByPath $exePath).Count -eq 0) { return }
        Start-Sleep -Milliseconds 500
    }
    throw "processo $exePath nao terminou em 15s"
}

# Start/Stop NAO bloqueantes + timeout: Start-Service/Stop-Service do PS 5.1
# esperam sem limite em StartPending/StopPending e a tarefa morreria sem rollback.
function Stop-SvcSafe([string]$name) {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -eq "Stopped") { return }
    Write-Log "parando servico $name"
    $svcPid = (Get-SvcInfo $name).ProcessId
    try { $svc.Stop() } catch { Write-Log "aviso: Stop() de ${name}: $($_.Exception.Message)" }
    try {
        $svc.WaitForStatus("Stopped", $SvcTimeout)
    } catch {
        if ($svcPid -and $svcPid -ne 0) {
            Write-Log "servico $name nao parou em 30s, matando PID $svcPid"
            Stop-Process -Id $svcPid -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
        }
        $svc.Refresh()
        if ($svc.Status -ne "Stopped") { throw "servico $name nao parou (status $($svc.Status))" }
    }
}

function Start-SvcSafe([string]$name) {
    Write-Log "iniciando servico $name"
    $svc = Get-Service -Name $name
    $svc.Start()
    try { $svc.WaitForStatus("Running", $SvcTimeout) }
    catch { $svc.Refresh(); throw "servico $name nao chegou a Running em 30s (status $($svc.Status))" }
    return (Get-SvcInfo $name).ProcessId
}

# Saudavel = Running com o MESMO PID ao longo de N segundos. Foto instantanea nao
# serve: com restart/5000 configurado, um servico em crash-loop aparece "Running"
# entre uma queda e outra (achado no teste local 14/12, cenario C).
function Test-SvcHealthy([string]$name, [int]$seconds = 10) {
    $s1 = Get-SvcInfo $name
    if (-not $s1 -or $s1.State -ne "Running" -or $s1.ProcessId -eq 0) { return $false }
    Start-Sleep -Seconds $seconds
    $s2 = Get-SvcInfo $name
    return [bool]($s2 -and $s2.State -eq "Running" -and $s2.ProcessId -eq $s1.ProcessId)
}

function Confirm-Stable([string]$name, [int]$expectedPid, [int]$seconds) {
    Write-Log "aguardando ${seconds}s pra confirmar estabilidade de $name"
    Start-Sleep -Seconds $seconds
    $s = Get-SvcInfo $name
    if ($s.State -ne "Running" -or $s.ProcessId -ne $expectedPid) {
        throw "servico $name instavel (status $($s.State), PID $expectedPid -> $($s.ProcessId))"
    }
}

function Invoke-Sc([string[]]$scArgs) {
    $out = & sc.exe @scArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sc.exe $($scArgs -join ' ') falhou ($LASTEXITCODE): $out" }
}

function Register-AgentService([string]$name, [string]$display, [string]$description, [string]$exePath) {
    $binPath = "`"$exePath`""
    if (Get-Service -Name $name -ErrorAction SilentlyContinue) {
        Write-Log "servico $name ja existe, atualizando binPath"
        Invoke-Sc @("config", $name, "binPath=", $binPath, "start=", "auto", "obj=", "LocalSystem")
    } else {
        Write-Log "criando servico $name -> $exePath"
        Invoke-Sc @("create", $name, "binPath=", $binPath, "start=", "auto", "DisplayName=", $display)
    }
    Invoke-Sc @("description", $name, $description)
    # Reinicia sozinho em falha: 5s, 30s, depois 60s; zera o contador a cada 24h.
    Invoke-Sc @("failure", $name, "reset=", "86400", "actions=", "restart/5000/restart/30000/restart/60000")
    # Aplica as acoes de falha tambem quando o processo sai com codigo de erro (nao so crash).
    Invoke-Sc @("failureflag", $name, "1")
}

function Remove-ServiceSafe([string]$name) {
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { return }
    try { Stop-SvcSafe $name } catch { Write-Log "aviso: $($_.Exception.Message)" }
    & sc.exe delete $name | Out-Null
    # 1072 = ja marcado pra exclusao (some quando o ultimo handle fechar)
    Write-Log "rollback: sc delete $name -> exit $LASTEXITCODE"
}

function Start-Loose([string]$exePath) {
    if ($exePath -and (Test-Path $exePath)) {
        Start-Process -FilePath $exePath -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden
        Write-Log "rollback: processo solto relancado $(Split-Path $exePath -Leaf)"
    }
}

# Servico roda como SYSTEM: pasta de binarios so pode ser gravavel por SYSTEM e
# Administradores. Raiz de C:\ herda "Authenticated Users: Modify" -- sem isso,
# qualquer usuario da loja trocaria o exe e viraria SYSTEM. SIDs pra independer
# de idioma: S-1-5-18 SYSTEM, S-1-5-32-544 Administradores, S-1-5-32-545 Usuarios.
function Protect-Dir([string]$dir) {
    $out = & icacls.exe $dir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls em $dir falhou ($LASTEXITCODE): $out" }
    Write-Log "ACL endurecida em $dir (SYSTEM/Admins: total, Usuarios: leitura)"
}

function Test-ApiToken([string]$settingsPath) {
    $cfg = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $tok = $null
    if ($cfg.CompanionAgent) { $tok = $cfg.CompanionAgent.ApiToken }
    if ([string]::IsNullOrWhiteSpace($tok)) {
        # variavel de USUARIO nao existe sob LocalSystem: so vale a de maquina
        $tok = [Environment]::GetEnvironmentVariable("COMPANIONAGENT_APITOKEN", "Machine")
    }
    return -not [string]::IsNullOrWhiteSpace($tok)
}

# ---------------------------------------------------------------------------
$logDir = Split-Path $LogPath
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
Write-Log "==== install-services.ps1 inicio (usuario: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)) ===="

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Log "RESULT: FAIL precisa rodar como administrador/SYSTEM"; exit 1 }

# Duas instancias simultaneas (operador disparando de novo) se sabotariam: uma
# para/remove o que a outra acabou de subir.
$mutex = New-Object Threading.Mutex($false, "Global\IPBanSaaSInstallServices")
$gotMutex = $false
try { $gotMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $gotMutex = $true }
if (-not $gotMutex) { Write-Log "RESULT: FAIL outra instancia ja esta em execucao"; exit 1 }

$state = @{
    IpBanWasLoose = $false; CompanionWasLoose = $false
    IpBanServiceCreated = $false; CompanionServiceCreated = $false
    CompanionServiceExisted = $false; CompanionTouched = $false
    CompanionBackup = $null
}
$ipbanExe = $null; $companionExe = $null; $companionDirReal = $null
$zip = $null; $zipDownloaded = $false; $stagingRoot = $null
$exitCode = 1

try {
    if ($CompanionZipUrlFile) {
        if (-not (Test-Path $CompanionZipUrlFile)) { throw "arquivo de URL nao encontrado: $CompanionZipUrlFile" }
        $lines = @(Get-Content $CompanionZipUrlFile | Where-Object { $_.Trim() })
        Remove-Item $CompanionZipUrlFile -Force
        $CompanionZipUrl = $lines[0].Trim()
        if ($lines.Count -ge 2) { $CompanionZipSha256 = $lines[1].Trim() }
    }

    # 1. Localizar exes: processo rodando > servico ja existente > padrao
    $ipbanExe = Get-RunningExePath $IpBanExeName
    if ($ipbanExe) { $state.IpBanWasLoose = -not (Get-Service $IpBanService -ErrorAction SilentlyContinue) }
    if (-not $ipbanExe) { $ipbanExe = Get-ServiceExePath $IpBanService }
    if (-not $ipbanExe) { $ipbanExe = Join-Path $IpBanDir $IpBanExeName }
    if (-not (Test-Path $ipbanExe)) { throw "IPBan nao encontrado em $ipbanExe" }

    $companionExe = Get-RunningExePath $CompanionExeName
    if ($companionExe) { $state.CompanionWasLoose = -not (Get-Service $CompanionService -ErrorAction SilentlyContinue) }
    if (-not $companionExe) { $companionExe = Get-ServiceExePath $CompanionService }
    if (-not $companionExe -and $CompanionDir) { $companionExe = Join-Path $CompanionDir $CompanionExeName }
    if (-not $companionExe) { $companionExe = Join-Path $IpBanDir "CompanionAgent\$CompanionExeName" }
    if (-not (Test-Path $companionExe)) { throw "CompanionAgent nao encontrado em $companionExe (use -CompanionDir)" }
    $companionDirReal = Split-Path $companionExe
    $settings = Join-Path $companionDirReal "appsettings.json"
    if (-not (Test-Path $settings)) { throw "appsettings.json ausente em $companionDirReal" }
    if (-not (Test-ApiToken $settings)) { throw "ApiToken vazio em $settings (nem COMPANIONAGENT_APITOKEN de maquina) -- agent tomaria 401 pra sempre" }

    Write-Log "IPBan: $ipbanExe (solto=$($state.IpBanWasLoose))"
    Write-Log "Companion: $companionExe (solto=$($state.CompanionWasLoose))"

    # 2. ACL antes de qualquer binario ser trocado ou registrado como servico
    $ipbanDirReal = Split-Path $ipbanExe
    Protect-Dir $ipbanDirReal
    if (-not $companionDirReal.StartsWith($ipbanDirReal + "\", [StringComparison]::OrdinalIgnoreCase)) { Protect-Dir $companionDirReal }

    # 3. Pacote novo do CompanionAgent: validar tudo ANTES de parar qualquer coisa
    $stagingDir = $null
    if ($CompanionZipUrl -or $CompanionZipPath) {
        # staging dentro da pasta ja protegida, nome imprevisivel (C:\Windows\Temp
        # aceita pasta criada por usuario comum -> troca de DLL antes da copia)
        $stagingRoot = Join-Path $ipbanDirReal ("_staging-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $stagingRoot | Out-Null
        $zip = $CompanionZipPath
        if ($CompanionZipUrl) {
            $zip = Join-Path $stagingRoot "companion-svc.zip"
            $zipDownloaded = $true
            Write-Log "baixando pacote do CompanionAgent"
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $ProgressPreference = "SilentlyContinue"
            Invoke-WebRequest -Uri $CompanionZipUrl -OutFile $zip -UseBasicParsing -TimeoutSec 300
        }
        if (-not (Test-Path $zip)) { throw "zip do CompanionAgent nao encontrado: $zip" }
        if ($CompanionZipSha256) {
            $hash = (Get-FileHash -Path $zip -Algorithm SHA256).Hash
            if ($hash -ne $CompanionZipSha256.ToUpperInvariant()) { throw "SHA256 do zip nao confere (esperado $CompanionZipSha256, veio $hash)" }
            Write-Log "SHA256 do pacote confere"
        } elseif ($zipDownloaded) {
            throw "zip baixado sem SHA256 pra conferir -- recusado"
        }
        $extractDir = Join-Path $stagingRoot "x"
        Expand-Archive -Path $zip -DestinationPath $extractDir -Force
        # aceita zip com os arquivos na raiz ou dentro de uma subpasta unica
        $newExe = Get-ChildItem -Path $extractDir -Filter $CompanionExeName -Recurse | Select-Object -First 1
        if (-not $newExe) { throw "zip nao contem $CompanionExeName" }
        $stagingDir = $newExe.DirectoryName
        # O exe e so o apphost (~150KB); o codigo fica no CompanionAgent.dll. hostfxr/coreclr
        # provam que o pacote e self-contained -- a maquina do Bruno NAO tem runtime .NET
        # (06/12: build framework-dependente morria com "No frameworks were found").
        foreach ($req in @("CompanionAgent.dll", "CompanionAgent.runtimeconfig.json", "hostfxr.dll", "coreclr.dll")) {
            if (-not (Test-Path (Join-Path $stagingDir $req))) { throw "pacote incompleto/nao self-contained: falta $req" }
        }
        $pkgMB = [math]::Round(((Get-ChildItem $stagingDir -Recurse -File | Measure-Object Length -Sum).Sum)/1MB, 1)
        Write-Log "pacote novo validado (self-contained, $pkgMB MB)"
    }

    # 4a. IPBan: parar (servico ou processo solto) e registrar servico
    $state.IpBanServiceCreated = -not (Get-Service $IpBanService -ErrorAction SilentlyContinue)
    Stop-SvcSafe $IpBanService
    Stop-LooseProcess $ipbanExe
    Register-AgentService $IpBanService "IPBan" "IPBan - bloqueio de brute force (RDP etc.) no Windows Firewall" $ipbanExe
    $ipbanPid = Start-SvcSafe $IpBanService
    # IPBan estavel ANTES de mexer no Companion: se o IPBan nao fica de pe, o
    # Companion nem e tocado e o rollback so precisa cuidar do IPBan.
    Confirm-Stable $IpBanService $ipbanPid $StabilitySeconds

    # 4b. CompanionAgent: parar, atualizar binario (se veio pacote), registrar servico
    $state.CompanionServiceExisted = [bool](Get-Service $CompanionService -ErrorAction SilentlyContinue)
    $state.CompanionServiceCreated = -not $state.CompanionServiceExisted
    $state.CompanionTouched = $true
    Stop-SvcSafe $CompanionService
    Stop-LooseProcess $companionExe
    if ($stagingDir) {
        # backup dentro da pasta protegida: o rollback copia ele de volta como binario SYSTEM
        $backup = Join-Path $ipbanDirReal "_backup-companion-$(Get-Date -Format yyyyMMdd-HHmmss)"
        Copy-Item -Path $companionDirReal -Destination $backup -Recurse -Force
        $state.CompanionBackup = $backup
        Write-Log "backup do CompanionAgent antigo em $backup"
        Get-ChildItem -Path $stagingDir -Recurse -File | Where-Object { $_.Name -ne "appsettings.json" } | ForEach-Object {
            $rel = $_.FullName.Substring($stagingDir.Length).TrimStart('\')
            $dest = Join-Path $companionDirReal $rel
            $destDir = Split-Path $dest
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item -Path $_.FullName -Destination $dest -Force
        }
        Write-Log "binarios novos copiados (appsettings.json preservado)"
    }
    Register-AgentService $CompanionService "IPBan Companion" "IPBan SaaS - heartbeat e comandos ban/unban do servidor central" $companionExe
    $companionPid = Start-SvcSafe $CompanionService

    # 5. Estabilidade do Companion; IPBan reconferido (mesmo PID desde o start)
    Confirm-Stable $CompanionService $companionPid $StabilitySeconds
    $s = Get-SvcInfo $IpBanService
    if ($s.State -ne "Running" -or $s.ProcessId -ne $ipbanPid) {
        throw "servico $IpBanService caiu durante a troca do Companion (PID $ipbanPid -> $($s.ProcessId))"
    }
    $ipbanLog = Join-Path $ipbanDirReal "logfile.txt"
    if (Test-Path $ipbanLog) {
        Write-Log "logfile.txt do IPBan ultima escrita: $((Get-Item $ipbanLog).LastWriteTime)"
    }

    # backups antigos: manter so os N mais recentes (dezenas de MB cada)
    if ($ipbanDirReal) {
        Get-ChildItem -Path $ipbanDirReal -Directory -Filter "_backup-companion-*" |
            Sort-Object Name -Descending | Select-Object -Skip $KeepBackups |
            ForEach-Object { Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Write-Log "RESULT: OK IPBan e IPBanCompanion rodando como servico (auto, restart em falha)"
    $exitCode = 0
}
catch {
    $err = $_
    Write-Log "ERRO: $($err.Exception.Message)"

    # Rollback 1 -- IPBan PRIMEIRO e isolado: a maquina nao pode ficar sem IPBan.
    try {
        if (Test-SvcHealthy $IpBanService) {
            # Servico saudavel (novo ou antigo) e melhor que processo solto: mantem.
            Write-Log "rollback: servico $IpBanService saudavel (mesmo PID por 10s), mantido"
        } else {
            if (Get-Service $IpBanService -ErrorAction SilentlyContinue) {
                try { [void](Start-SvcSafe $IpBanService) } catch { Write-Log "rollback: $($_.Exception.Message)" }
            }
            if (-not (Test-SvcHealthy $IpBanService)) {
                if ($state.IpBanServiceCreated) {
                    Remove-ServiceSafe $IpBanService
                } elseif (Get-Service $IpBanService -ErrorAction SilentlyContinue) {
                    # servico pre-existente que nao para de pe: desliga o restart automatico
                    # pra nao disputar firewall/sqlite com o processo solto relancado abaixo
                    try { Stop-SvcSafe $IpBanService; Invoke-Sc @("config", $IpBanService, "start=", "demand") } catch { Write-Log "rollback: $($_.Exception.Message)" }
                    Write-Log "rollback: servico $IpBanService pre-existente instavel, parado e start=demand"
                }
                if ($ipbanExe -and (Get-ProcsByPath $ipbanExe).Count -eq 0) { Start-Loose $ipbanExe }
            }
        }
    } catch {
        Write-Log "ERRO no rollback do IPBan: $($_.Exception.Message)"
        try { if ($ipbanExe -and (Get-ProcsByPath $ipbanExe).Count -eq 0) { Start-Loose $ipbanExe } } catch {}
    }

    # Rollback 2 -- Companion, cada passo isolado (falha aqui nao afeta o IPBan)
    if ($state.CompanionTouched) {
        try { Stop-SvcSafe $CompanionService } catch { Write-Log "rollback: $($_.Exception.Message)" }
        try { if ($companionExe) { Stop-LooseProcess $companionExe } } catch { Write-Log "rollback: $($_.Exception.Message)" }
        if ($state.CompanionBackup -and (Test-Path $state.CompanionBackup)) {
            try {
                Copy-Item -Path (Join-Path $state.CompanionBackup "*") -Destination $companionDirReal -Recurse -Force
                Write-Log "rollback: binarios antigos do CompanionAgent restaurados"
            } catch { Write-Log "ERRO restaurando CompanionAgent: $($_.Exception.Message)" }
        }
        try {
            if ($state.CompanionServiceCreated) {
                Remove-ServiceSafe $CompanionService
                if ($state.CompanionWasLoose) { Start-Loose $companionExe }
            } elseif ($state.CompanionServiceExisted) {
                [void](Start-SvcSafe $CompanionService)
            }
        } catch { Write-Log "ERRO religando CompanionAgent: $($_.Exception.Message)" }
    }

    Write-Log "RESULT: FAIL $($err.Exception.Message)"
    $exitCode = 1
}
finally {
    if ($stagingRoot -and (Test-Path $stagingRoot)) { Remove-Item $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if ($gotMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
