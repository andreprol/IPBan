<#
.SYNOPSIS
    Instala (do zero ou sobre o que ja existe) ou desinstala IPBan e CompanionAgent
    como Servicos do Windows, sem interacao na tela.

.DESCRIPTION
    Pendencia 5 (07/12/2026): na maquina do Bruno os dois rodavam como processo
    solto (Start-Process) e o IPBan parou sozinho em 06/12 ao fechar uma janela.

    -Action Install (padrao):
      0. Le e APAGA na hora os arquivos de entrada sensiveis: -IpBanZipUrlFile /
         -CompanionZipUrlFile (URL SAS na linha 1, SHA256 na linha 2) e
         -EnrollFile (JSON { "centralUrl": "...", "token": "ipbm_..." }). O
         -EnrollFile e apagado em QUALQUER desfecho e o token nunca vai pro log.
      1. Acha os exes em execucao (ou servico, ou caminhos padrao). IPBan ausente
         e -IpBanZipUrlFile dado -> instalacao DO ZERO: baixa, confere SHA256
         (obrigatorio) e extrai em $IpBanDir. Companion ausente e pacote dele
         dado -> extrai em -CompanionDir (padrao C:\CompanionAgent).
      2. Endurece a ACL das pastas (servico roda como SYSTEM: usuario comum com
         escrita na pasta viraria SYSTEM trocando o exe).
      3. (Opcional) Valida o pacote novo do CompanionAgent (SHA256, self-contained).
         -EnrollFile -> appsettings.json do Companion recebe ApiToken,
         CentralServerBaseUrl, IpBanDirectory e IpBanSqlitePath (outras chaves
         mantidas). Impoe no ipban.override.config UseDefaultBannedIPAddressHandler
         =false e ProcessInternalIPAddresses=false, preservando Blacklist (escrita
         pelo Companion) e o resto; override ilegivel nao e sobrescrito.
      4. Cria/atualiza os servicos "IPBan" e "IPBanCompanion" (start=auto,
         LocalSystem, restart automatico em falha) e troca os binarios do
         Companion PRESERVANDO o appsettings.json da maquina (ApiToken/URL).
      5. Confirma que os dois continuam de pe, com o MESMO PID, apos N segundos.
      6. Em falha: rollback. Prioridade absoluta = nunca deixar a maquina pior:
         - IPBan que ja existia: servico saudavel e mantido; senao processo solto
           relancado. Companion volta ao binario/estado anterior em bloco
           separado -- uma falha la nunca impede a recuperacao do IPBan.
         - Instalacao do zero: para e remove os servicos criados e as regras de
           firewall do IPBan ($FirewallRulePrefix*), arquivos ficam pra
           diagnostico. A maquina volta a ficar sem IPBan.

    -Action Uninstall: para e remove os servicos IPBanCompanion e IPBan, para
      processos soltos nas pastas conhecidas, remove as regras de firewall cujo
      DisplayName comeca com $FirewallRulePrefix. NAO apaga pastas (log fica).

    Escrito pra rodar como SYSTEM via tarefa agendada (ver
    dispatch-install-services.ps1), porque o canal run_powershell do Delirio
    Manager mata o PowerShell em 30s. Resultado vai pra $LogPath; a ultima linha
    e "RESULT: OK ..." ou "RESULT: FAIL <motivo>".

    ASCII puro de proposito: PowerShell 5.1 le .ps1 sem BOM como ANSI.

.EXAMPLE
    .\install-services.ps1 -CompanionZipPath C:\IPBan\companion-svc.zip
.EXAMPLE
    .\install-services.ps1 -IpBanZipUrlFile C:\Windows\Temp\x1.txt -CompanionZipUrlFile C:\Windows\Temp\x2.txt -EnrollFile C:\Windows\Temp\x3.json
.EXAMPLE
    .\install-services.ps1 -Action Uninstall
#>
param(
    [ValidateSet("Install", "Uninstall")][string]$Action = "Install",
    [string]$IpBanDir = "C:\IPBan",
    [string]$CompanionDir,
    [string]$CompanionZipUrl,
    [string]$CompanionZipPath,
    [string]$CompanionZipSha256,
    # URL (linha 1) + SHA256 (linha 2) lidos de arquivo: a URL SAS tem '%' e '&',
    # que nao convem passar como argumento de tarefa agendada (expande %VAR%).
    [string]$CompanionZipUrlFile,
    # Mesmo formato, pacote do IPBan (so usado quando o IPBan nao esta instalado).
    [string]$IpBanZipUrlFile,
    # JSON { "centralUrl": "https://...", "token": "ipbm_..." } -- apagado sempre.
    [string]$EnrollFile,
    [string]$LogPath = "C:\IPBan\install-services.log",
    [int]$StabilitySeconds = 20,
    [int]$KeepBackups = 3,
    # So pra teste isolado (ex: simular o IPBan com outro exe service-aware)
    [string]$IpBanServiceName = "IPBan",
    [string]$CompanionServiceName = "IPBanCompanion",
    [string]$IpBanExeName = "DigitalRuby.IPBan.exe",
    # Prefixo (DisplayName) das regras que o IPBan cria. Padrao restrito: um
    # prefixo vazio/curinga apagaria regras de firewall alheias.
    [ValidatePattern('^[A-Za-z][A-Za-z0-9]{2,}_$')][string]$FirewallRulePrefix = "IPBan_"
)

$ErrorActionPreference = "Stop"
$IpBanService = $IpBanServiceName
$CompanionService = $CompanionServiceName
$CompanionExeName = "CompanionAgent.exe"
$DefaultCompanionDir = "C:\CompanionAgent"
$OverrideFileName = "ipban.override.config"
# Marca uma instalacao do zero ainda nao concluida: se ela falhar e o operador
# rodar de novo, a sobra no disco continua sendo tratada como "do zero" (rollback
# remove tudo em vez de relancar um IPBan solto que a maquina nunca teve).
$FreshMarkerName = "_instalacao-do-zero.pendente"
$SvcTimeout = [TimeSpan]::FromSeconds(30)

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
    # Write-Host, NUNCA Write-Output: Write-Output entra no valor de retorno de
    # qualquer funcao que loga (Start-SvcSafe devolvia [linha, PID] em vez do PID
    # e a checagem de estabilidade falhava -- achado no teste local 14/12).
    Write-Host $line
}

# Arquivos de entrada com segredo (token, URL SAS) nunca ficam no disco depois
# do script, qualquer que seja o desfecho.
function Remove-SensitiveInputs {
    foreach ($f in @($EnrollFile, $IpBanZipUrlFile, $CompanionZipUrlFile)) {
        if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    }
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

# Devolve o exit code do sc delete (0 = ok, 1072 = ja marcado pra exclusao).
function Remove-ServiceSafe([string]$name, [string]$context = "rollback") {
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { return 0 }
    try { Stop-SvcSafe $name } catch { Write-Log "aviso: $($_.Exception.Message)" }
    & sc.exe delete $name | Out-Null
    $rc = $LASTEXITCODE
    # 1072 = ja marcado pra exclusao (some quando o ultimo handle fechar)
    Write-Log "${context}: sc delete $name -> exit $rc"
    return $rc
}

function Start-Loose([string]$exePath) {
    if ($exePath -and (Test-Path $exePath)) {
        Start-Process -FilePath $exePath -WorkingDirectory (Split-Path $exePath) -WindowStyle Hidden
        Write-Log "rollback: processo solto relancado $(Split-Path $exePath -Leaf)"
    }
}

# Regras do IPBan tem o nome no DisplayName (o Name e um GUID).
function Remove-PrefixedFirewallRules {
    $rules = @(Get-NetFirewallRule -DisplayName "$FirewallRulePrefix*" -ErrorAction SilentlyContinue)
    if ($rules.Count -eq 0) { Write-Log "nenhuma regra de firewall $FirewallRulePrefix* encontrada"; return }
    $rules | Remove-NetFirewallRule -ErrorAction Stop
    $left = @(Get-NetFirewallRule -DisplayName "$FirewallRulePrefix*" -ErrorAction SilentlyContinue).Count
    Write-Log "regras de firewall $FirewallRulePrefix* removidas: $($rules.Count - $left) de $($rules.Count)"
    if ($left -gt 0) { throw "sobraram $left regras de firewall $FirewallRulePrefix*" }
}

# icacls com stderr capturado como texto. No PS 5.1, "2>&1" com
# ErrorActionPreference=Stop transforma QUALQUER linha de stderr (ex.: "Acesso
# negado" num item com /C) em erro terminante -- o chamador decide pelo exit code
# e pelo estado real, nao pelo stderr. $LASTEXITCODE fica valendo apos a chamada.
function Invoke-Icacls {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { $o = & icacls.exe @args 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $prev }
    return ($o -join " | ")
}

# Servico roda como SYSTEM: pasta de binarios so pode ser gravavel por SYSTEM e
# Administradores. Raiz de C:\ herda "Authenticated Users: Modify" -- sem isso,
# qualquer usuario da loja trocaria o exe e viraria SYSTEM. SIDs pra independer
# de idioma: S-1-5-18 SYSTEM, S-1-5-32-544 Administradores, S-1-5-32-545 Usuarios.
#
# Dono vai pra Administradores (pasta e tudo dentro) ANTES das permissoes: dono
# tem WRITE_DAC implicito, entao quem criou a pasta (ex.: usuario da loja criando
# C:\IPBan antes da instalacao) poderia devolver a escrita pra si mesmo. Entradas
# explicitas de outros SIDs na pasta (que /grant:r nao toca) sao removidas.
#
# /C faz o icacls sair com 0 mesmo quando TODOS os objetos falham: o resultado e
# conferido lendo o dono de verdade. Pasta com outro dono = falha; itens dentro
# sao melhor-esforco (contados e logados).
function Protect-Dir([string]$dir) {
    $out = Invoke-Icacls $dir /setowner "*S-1-5-32-544" /T /C /Q
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner em $dir falhou ($LASTEXITCODE): $out" }
    $owner = Get-OwnerSid $dir
    if ($owner -ne "S-1-5-32-544") { throw "dono de $dir continua $owner depois do icacls /setowner (precisa ser Administradores): $out" }
    $notAdmin = @(Get-ChildItem -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { (Get-OwnerSid $_.FullName) -ne "S-1-5-32-544" }).Count
    if ($notAdmin -gt 0) { Write-Log "AVISO: $notAdmin itens dentro de $dir continuam com outro dono (icacls /setowner /C)" }
    $out = Invoke-Icacls $dir /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX"
    if ($LASTEXITCODE -ne 0) { throw "icacls em $dir falhou ($LASTEXITCODE): $out" }
    Remove-ForeignAces $dir @("S-1-5-18", "S-1-5-32-544", "S-1-5-32-545")
    Write-Log "ACL endurecida em $dir (dono: Admins; SYSTEM/Admins: total, Usuarios: leitura)"
}

# SID do dono; $null se nem der pra ler a ACL.
function Get-OwnerSid([string]$path) {
    try { return (Get-Acl -LiteralPath $path).GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { return $null }
}

# Remove do DACL explicito qualquer SID fora da lista (allow ou deny).
function Remove-ForeignAces([string]$path, [string[]]$allowedSids) {
    $acl = Get-Acl -LiteralPath $path
    $foreign = @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
        ForEach-Object { $_.IdentityReference.Value } | Where-Object { $allowedSids -notcontains $_ } | Select-Object -Unique)
    foreach ($sid in $foreign) {
        $out = Invoke-Icacls $path /remove "*$sid"
        if ($LASTEXITCODE -ne 0) { throw "icacls /remove $sid em $path falhou ($LASTEXITCODE): $out" }
        Write-Log "ACL: entrada explicita de $sid removida de $path"
    }
}

# Arquivo com segredo (appsettings.json com o token da maquina): sem heranca,
# so SYSTEM e Administradores. Usuarios da loja nao leem.
function Protect-SecretFile([string]$path) {
    $out = Invoke-Icacls $path /inheritance:r /grant:r "*S-1-5-18:F" "*S-1-5-32-544:F"
    if ($LASTEXITCODE -ne 0) { throw "icacls em $path falhou ($LASTEXITCODE): $out" }
    Remove-ForeignAces $path @("S-1-5-18", "S-1-5-32-544")
}

# Itens da pasta que NAO sao deste script (o proprio .ps1 e o log podem estar la,
# o dispatcher baixa o script em C:\IPBan).
function Get-ForeignItems([string]$dir) {
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $own = @()
    if ($LogPath) { $own += [IO.Path]::GetFullPath($LogPath) }
    if ($PSCommandPath) { $own += [IO.Path]::GetFullPath($PSCommandPath) }
    # um "log" que e link nao e nosso (escrita como SYSTEM iria parar no alvo)
    return @(Get-ChildItem -LiteralPath $dir -Force | Where-Object {
        ($own -notcontains $_.FullName) -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
}

# Instalacao do zero numa pasta que ja existe com conteudo que nao e nosso (ou que
# e um junction/symlink): conteudo de origem desconhecida nao vira binario SYSTEM.
# Move a pasta inteira pro lado e recomeca numa vazia. O log, se estava la, e
# COPIADO de volta (arquivo novo, herda a ACL da pasta nova) -- nunca se a pasta
# era link ou o log e link (copiaria conteudo de um alvo arbitrario).
function Move-AsideIfForeign([string]$dir) {
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $isLink = [bool]((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
    $foreign = Get-ForeignItems $dir
    if (-not $isLink -and $foreign.Count -eq 0) { return $null }
    $aside = "$dir.preexisting-$(Get-Date -Format yyyyMMddHHmmss)"
    if (Test-Path -LiteralPath $aside) { $aside += "-" + [guid]::NewGuid().ToString("N").Substring(0, 8) }
    Move-Item -LiteralPath $dir -Destination $aside
    New-Item -ItemType Directory -Path $dir | Out-Null
    $logFull = [IO.Path]::GetFullPath($LogPath)
    $oldLog = Join-Path $aside (Split-Path $logFull -Leaf)
    if (-not $isLink -and (Split-Path $logFull) -eq [IO.Path]::GetFullPath($dir).TrimEnd('\') -and (Test-Path -LiteralPath $oldLog) -and
        -not ((Get-Item -LiteralPath $oldLog -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Copy-Item -LiteralPath $oldLog -Destination $logFull
    }
    Write-Log "pasta pre-existente $dir (link=$isLink, $($foreign.Count) itens de origem desconhecida) movida pra $aside; instalando numa pasta vazia"
    return $aside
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

# URL na linha 1, SHA256 na linha 2. O arquivo e apagado assim que lido.
function Read-UrlFile([string]$path, [string]$label) {
    if (-not (Test-Path -LiteralPath $path)) { throw "arquivo de URL do $label nao encontrado: $path" }
    $lines = @(Get-Content -LiteralPath $path | Where-Object { $_.Trim() })
    Remove-Item -LiteralPath $path -Force
    if ($lines.Count -lt 1) { throw "arquivo de URL do $label vazio" }
    $r = @{ Url = $lines[0].Trim(); Sha = $null }
    if ($lines.Count -ge 2) { $r.Sha = $lines[1].Trim() }
    return $r
}

# Le o cadastro da maquina e apaga o arquivo na hora. Nenhuma mensagem de erro
# carrega o conteudo (o token nunca pode ir pro log).
function Read-EnrollFile([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw "EnrollFile nao encontrado: $path" }
    $raw = $null
    try { $raw = [IO.File]::ReadAllText($path) }
    finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    $e = $null
    try { $e = $raw | ConvertFrom-Json } catch { $e = $null }
    if (-not $e) { throw "EnrollFile nao e JSON valido (conteudo nao registrado no log)" }
    $url = ([string]$e.centralUrl).Trim()
    $tok = ([string]$e.token).Trim()
    $u = $null
    if (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -ne "https") {
        throw "EnrollFile: centralUrl ausente ou nao e https://"
    }
    if ($tok -notmatch '^ipbm_[A-Za-z0-9_-]+$') { throw "EnrollFile: token ausente ou fora do formato ipbm_..." }
    return @{ CentralUrl = $url; Token = $tok }
}

# Grava UTF-8 sem BOM via temporario + troca: leitor nunca ve arquivo pela metade.
# [NullString]::Value e nao $null: o PS 5.1 converte $null em "" pra parametro
# string de metodo .NET e o File.Replace recusa "" como caminho de backup.
#
# -Secret: nenhum instante com o conteudo legivel por Usuarios. O temporario e
# fechado ANTES de receber o texto; o destino tambem, porque File.Replace mantem
# a DACL do arquivo substituido.
function Write-Utf8FileAtomic([string]$path, [string]$text, [switch]$Secret) {
    $tmp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        if ($Secret) {
            if (Test-Path -LiteralPath $path) { Protect-SecretFile $path }
            [IO.File]::WriteAllText($tmp, "")
            Protect-SecretFile $tmp
        }
        [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $path) }
        if ($Secret) { Protect-SecretFile $path }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# Baixa (ou usa o zip local), confere SHA256, extrai no staging e confere que o
# pacote e self-contained. Devolve a pasta que contem o exe. URL file:// aceita
# (pacote numa pasta/compartilhamento local).
function Get-ValidatedPackage([string]$label, [string]$url, [string]$path, [string]$sha, [string]$exeName, [string[]]$required) {
    $zip = $path
    $downloaded = $false
    if ($url) {
        $zip = Join-Path $stagingRoot "$label.zip"
        $downloaded = $true
        Write-Log "baixando pacote do $label"
        $uri = [Uri]$url
        if ($uri.IsFile) {
            Copy-Item -LiteralPath $uri.LocalPath -Destination $zip -Force
        } else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $ProgressPreference = "SilentlyContinue"
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 300
        }
    }
    if (-not $zip -or -not (Test-Path $zip)) { throw "zip do $label nao encontrado: $zip" }
    if ($sha) {
        $hash = (Get-FileHash -Path $zip -Algorithm SHA256).Hash
        if ($hash -ne $sha.ToUpperInvariant()) { throw "SHA256 do zip do $label nao confere (esperado $sha, veio $hash)" }
        Write-Log "SHA256 do pacote do $label confere"
    } elseif ($downloaded) {
        throw "zip do $label baixado sem SHA256 pra conferir -- recusado"
    }
    $extractDir = Join-Path $stagingRoot "x-$label"
    Expand-Archive -Path $zip -DestinationPath $extractDir -Force
    # aceita zip com os arquivos na raiz ou dentro de uma subpasta unica
    $newExe = Get-ChildItem -Path $extractDir -Filter $exeName -Recurse | Select-Object -First 1
    if (-not $newExe) { throw "zip do $label nao contem $exeName" }
    $dir = $newExe.DirectoryName
    # O exe e so o apphost (~150KB); o codigo fica na dll. hostfxr/coreclr provam
    # que o pacote e self-contained -- a maquina do Bruno NAO tem runtime .NET
    # (06/12: build framework-dependente morria com "No frameworks were found").
    foreach ($req in $required) {
        if (-not (Test-Path (Join-Path $dir $req))) { throw "pacote do $label incompleto/nao self-contained: falta $req" }
    }
    $pkgMB = [math]::Round(((Get-ChildItem $dir -Recurse -File | Measure-Object Length -Sum).Sum)/1MB, 1)
    Write-Log "pacote do $label validado (self-contained, $pkgMB MB)"
    return $dir
}

# Copia preservando a estrutura de subpastas. Arquivos em $keepExisting so sao
# copiados se ainda nao existirem no destino (appsettings.json da maquina,
# override do IPBan).
function Copy-PackageFiles([string]$src, [string]$dest, [string[]]$keepExisting) {
    Get-ChildItem -Path $src -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($src.Length).TrimStart('\')
        $target = Join-Path $dest $rel
        if (($keepExisting -contains $_.Name) -and (Test-Path -LiteralPath $target)) { return }
        $targetDir = Split-Path $target
        if (-not (Test-Path $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $target -Force
    }
}

# appsettings.json com o cadastro aplicado; demais chaves preservadas.
function New-EnrolledSettingsJson([string]$basePath, $enroll, [string]$ipbanDir) {
    $obj = $null
    if ($basePath) {
        try { $obj = Get-Content -LiteralPath $basePath -Raw | ConvertFrom-Json } catch { $obj = $null }
        if (-not $obj) { throw "appsettings.json ilegivel em $basePath -- nao alterado" }
    } else {
        $obj = New-Object PSObject
    }
    if (-not $obj.CompanionAgent) { $obj | Add-Member -NotePropertyName CompanionAgent -NotePropertyValue (New-Object PSObject) -Force }
    $ca = $obj.CompanionAgent
    $ca | Add-Member -NotePropertyName CentralServerBaseUrl -NotePropertyValue $enroll.CentralUrl -Force
    $ca | Add-Member -NotePropertyName ApiToken -NotePropertyValue $enroll.Token -Force
    $ca | Add-Member -NotePropertyName IpBanDirectory -NotePropertyValue $ipbanDir -Force
    # o pacote vem com C:\Program Files\IPBan\ipban.sqlite: segue o IpBanDirectory real
    $ca | Add-Member -NotePropertyName IpBanSqlitePath -NotePropertyValue (Join-Path $ipbanDir "ipban.sqlite") -Force
    return ($obj | ConvertTo-Json -Depth 10)
}

# Impoe as duas chaves no override. Nunca recria um arquivo existente: so edita
# (ou insere) as chaves, preservando Blacklist (do Companion), Whitelist e o
# resto. Ilegivel -> nao mexe, loga e segue. Devolve $true se ficou imposto.
function Set-IpBanOverride([string]$dir) {
    $path = Join-Path $dir $OverrideFileName
    $enforced = [ordered]@{ UseDefaultBannedIPAddressHandler = "false"; ProcessInternalIPAddresses = "false" }
    if (-not (Test-Path -LiteralPath $path)) {
        $xml = @(
            '<?xml version="1.0"?>',
            '<configuration>',
            '  <appSettings>',
            '    <add key="UseDefaultBannedIPAddressHandler" value="false" />',
            '    <add key="ProcessInternalIPAddresses" value="false" />',
            '    <add key="Blacklist" value="" />',
            '  </appSettings>',
            '</configuration>',
            ''
        ) -join "`r`n"
        Write-Utf8FileAtomic $path $xml
        Write-Log "$OverrideFileName criado (UseDefaultBannedIPAddressHandler=false, ProcessInternalIPAddresses=false, Blacklist vazia)"
        return $true
    }
    $doc = New-Object Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    try { $doc.Load($path) } catch {
        Write-Log "AVISO: $OverrideFileName ilegivel, NAO alterado (IPBan segue com o que tem): $($_.Exception.Message)"
        return $false
    }
    if (-not $doc.DocumentElement -or $doc.DocumentElement.Name -ne "configuration") {
        Write-Log "AVISO: $OverrideFileName sem elemento <configuration>, NAO alterado"
        return $false
    }
    $appSettings = $doc.SelectSingleNode("/configuration/appSettings")
    if (-not $appSettings) { $appSettings = $doc.DocumentElement.AppendChild($doc.CreateElement("appSettings")) }
    $changed = @()
    foreach ($k in $enforced.Keys) {
        $nodes = @($appSettings.SelectNodes("add[@key='$k']"))
        if ($nodes.Count -eq 0) {
            $n = $doc.CreateElement("add")
            $n.SetAttribute("key", $k)
            $n.SetAttribute("value", $enforced[$k])
            [void]$appSettings.AppendChild($n)
            $changed += $k
        } else {
            foreach ($n in $nodes) {
                if ($n.GetAttribute("value") -ne $enforced[$k]) { $n.SetAttribute("value", $enforced[$k]); $changed += $k }
            }
        }
    }
    if ($changed.Count -eq 0) { Write-Log "$OverrideFileName ja tinha as chaves impostas"; return $true }
    $tmp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $doc.Save($tmp)
        for ($i = 1; ; $i++) {
            # IPBan/Companion podem estar lendo o arquivo nesse instante
            try { [IO.File]::Replace($tmp, $path, [NullString]::Value); break }
            catch [IO.IOException] { if ($i -ge 5) { throw }; Start-Sleep -Milliseconds 500 }
        }
    } catch {
        Write-Log "AVISO: nao consegui gravar $OverrideFileName, NAO alterado: $($_.Exception.Message)"
        return $false
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    Write-Log "${OverrideFileName}: chaves impostas ($(($changed | Select-Object -Unique) -join ', ')), demais preservadas"
    return $true
}

# Do zero = nada do IPBan rodando E (sem servico e sem exe, OU marcador presente).
# O marcador vence o servico registrado: depois de um Uninstall o "sc delete" pode
# voltar 1072 (servico ainda listado ate o ultimo handle fechar) e os arquivos
# ficam no disco -- sem isso, uma reinstalacao que falhe relancaria um IPBan solto
# numa maquina que estava sem IPBan.
function Test-IpBanFresh([bool]$running, [bool]$svcExisted, [bool]$exeExists, [bool]$markerExists) {
    if ($running) { return $false }
    if ($markerExists) { return $true }
    return (-not $svcExisted) -and (-not $exeExists)
}

function Set-FreshMarker([string]$dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return }
    Set-Content -LiteralPath (Join-Path $dir $FreshMarkerName) -Value (Get-Date -Format o) -Encoding ASCII
    Write-Log "marcador $FreshMarkerName gravado em $dir (proxima instalacao trata como do zero)"
}

function Invoke-Uninstall {
    $errs = @()
    # Exes conhecidos ANTES de apagar os servicos (o caminho vem do registro deles)
    $exePaths = @()
    foreach ($n in @($CompanionService, $IpBanService)) { $p = Get-ServiceExePath $n; if ($p) { $exePaths += $p } }
    $ipbanDirs = @($IpBanDir)
    $svcIpBanExe = Get-ServiceExePath $IpBanService
    if ($svcIpBanExe) { $ipbanDirs += (Split-Path $svcIpBanExe) }
    $exePaths += (Join-Path $IpBanDir $IpBanExeName)
    # @(...) por fora: um "if" devolve array de 1 item como string solta, e $x[-1] vira a ultima LETRA
    $compDirs = @(if ($CompanionDir) { $CompanionDir } else { (Join-Path $IpBanDir "CompanionAgent"), $DefaultCompanionDir })
    foreach ($d in $compDirs) { $exePaths += (Join-Path $d $CompanionExeName) }

    # Companion primeiro, IPBan depois; IPBan TEM que estar parado antes de tirar as
    # regras, senao ele recria.
    foreach ($n in @($CompanionService, $IpBanService)) {
        if (-not (Get-Service -Name $n -ErrorAction SilentlyContinue)) { Write-Log "servico $n nao existe"; continue }
        try {
            Stop-SvcSafe $n
            & sc.exe delete $n | Out-Null
            $rc = $LASTEXITCODE
            Write-Log "uninstall: sc delete $n -> exit $rc"
            if ($rc -ne 0 -and $rc -ne 1072) { $errs += "sc delete $n exit $rc" }
        } catch { $errs += $_.Exception.Message }
    }
    foreach ($p in ($exePaths | Select-Object -Unique)) {
        try { if ($p -and (Test-Path -LiteralPath $p)) { Stop-LooseProcess $p } } catch { $errs += $_.Exception.Message }
    }
    $other = Get-RunningExePath $IpBanExeName
    if ($other) { $errs += "IPBan ainda rodando fora das pastas conhecidas ($other) -- recriaria as regras" }
    try { Remove-PrefixedFirewallRules } catch { $errs += $_.Exception.Message }
    foreach ($d in ($ipbanDirs | Select-Object -Unique)) {
        try { Set-FreshMarker $d } catch { $errs += "marcador em ${d}: $($_.Exception.Message)" }
    }

    if ($errs.Count -gt 0) { Write-Log "RESULT: FAIL $($errs -join '; ')"; return 1 }
    Write-Log "RESULT: OK uninstalled"
    return 0
}

# ---------------------------------------------------------------------------
$logDir = Split-Path $LogPath
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
Write-Log "==== install-services.ps1 -Action $Action inicio (usuario: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)) ===="

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Remove-SensitiveInputs; Write-Log "RESULT: FAIL precisa rodar como administrador/SYSTEM"; exit 1 }

# Duas instancias simultaneas (operador disparando de novo) se sabotariam: uma
# para/remove o que a outra acabou de subir.
$mutex = New-Object Threading.Mutex($false, "Global\IPBanSaaSInstallServices")
$gotMutex = $false
try { $gotMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $gotMutex = $true }
if (-not $gotMutex) { Remove-SensitiveInputs; Write-Log "RESULT: FAIL outra instancia ja esta em execucao"; exit 1 }

if ($Action -eq "Uninstall") {
    $exitCode = 1
    try { $exitCode = Invoke-Uninstall }
    catch { Write-Log "RESULT: FAIL $($_.Exception.Message)"; $exitCode = 1 }
    finally {
        Remove-SensitiveInputs
        if ($gotMutex) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    exit $exitCode
}

$state = @{
    IpBanWasLoose = $false; CompanionWasLoose = $false
    IpBanServiceCreated = $false; CompanionServiceCreated = $false
    CompanionServiceExisted = $false; CompanionTouched = $false
    CompanionBackup = $null
    IpBanFresh = $false; IpBanStarted = $false; CompanionFresh = $false
}
$ipbanExe = $null; $companionExe = $null; $companionDirReal = $null
$stagingRoot = $null
$exitCode = 1

try {
    # 0. Entradas sensiveis: lidas e apagadas antes de qualquer outra coisa
    $ipbanPkg = $null
    if ($IpBanZipUrlFile) { $ipbanPkg = Read-UrlFile $IpBanZipUrlFile "IPBan" }
    if ($CompanionZipUrlFile) {
        $c = Read-UrlFile $CompanionZipUrlFile "CompanionAgent"
        $CompanionZipUrl = $c.Url
        if ($c.Sha) { $CompanionZipSha256 = $c.Sha }
    }
    $enroll = $null
    if ($EnrollFile) { $enroll = Read-EnrollFile $EnrollFile }
    $companionPkgGiven = [bool]($CompanionZipUrl -or $CompanionZipPath)

    # 1. Localizar exes: processo rodando > servico ja existente > padrao
    $ipbanExe = Get-RunningExePath $IpBanExeName
    $ipbanRunning = [bool]$ipbanExe
    $ipbanSvcExisted = [bool](Get-Service $IpBanService -ErrorAction SilentlyContinue)
    if ($ipbanExe) { $state.IpBanWasLoose = -not $ipbanSvcExisted }
    if (-not $ipbanExe) { $ipbanExe = Get-ServiceExePath $IpBanService }
    if (-not $ipbanExe) { $ipbanExe = Join-Path $IpBanDir $IpBanExeName }
    $ipbanDirReal = Split-Path $ipbanExe
    $freshMarker = Join-Path $ipbanDirReal $FreshMarkerName
    $ipbanExeExisted = Test-Path $ipbanExe
    # Do zero: ver Test-IpBanFresh (marcador = sobra de instalacao do zero que
    # falhou, ou de um Uninstall).
    $state.IpBanFresh = Test-IpBanFresh $ipbanRunning $ipbanSvcExisted $ipbanExeExisted (Test-Path $freshMarker)
    $fetchIpBan = $state.IpBanFresh -and [bool]$ipbanPkg
    if (-not (Test-Path $ipbanExe) -and -not $fetchIpBan) { throw "IPBan nao encontrado em $ipbanExe" }

    $companionExe = Get-RunningExePath $CompanionExeName
    if ($companionExe) { $state.CompanionWasLoose = -not (Get-Service $CompanionService -ErrorAction SilentlyContinue) }
    if (-not $companionExe) { $companionExe = Get-ServiceExePath $CompanionService }
    if (-not $companionExe) {
        # @(...) por fora: sem isso $cands[-1] era a ultima letra do caminho ("n" de "...\companion")
        $cands = @(if ($CompanionDir) { $CompanionDir } else { (Join-Path $IpBanDir "CompanionAgent"), $DefaultCompanionDir })
        foreach ($d in $cands) {
            $cand = Join-Path $d $CompanionExeName
            if (Test-Path $cand) { $companionExe = $cand; break }
        }
        if (-not $companionExe) {
            if (-not $companionPkgGiven) { throw "CompanionAgent nao encontrado em $($cands -join ' / ') (use -CompanionDir)" }
            $companionExe = Join-Path $cands[-1] $CompanionExeName
            $state.CompanionFresh = $true
        }
    }
    if (-not $state.CompanionFresh -and -not (Test-Path $companionExe)) { throw "CompanionAgent nao encontrado em $companionExe (use -CompanionDir)" }
    $companionDirReal = Split-Path $companionExe
    $settings = Join-Path $companionDirReal "appsettings.json"
    # Companion do zero: um appsettings.json que ja esteja na pasta e de origem
    # desconhecida (a pasta vai pro lado no passo 2) -- nao vale como token.
    if (-not $enroll -and -not $state.CompanionFresh) {
        if (Test-Path $settings) {
            if (-not (Test-ApiToken $settings)) { throw "ApiToken vazio em $settings (nem COMPANIONAGENT_APITOKEN de maquina) -- agent tomaria 401 pra sempre" }
        } else {
            throw "appsettings.json ausente em $companionDirReal"
        }
    }

    Write-Log "IPBan: $ipbanExe (solto=$($state.IpBanWasLoose), do zero=$($state.IpBanFresh))"
    if ($ipbanPkg -and -not $fetchIpBan) { Write-Log "pacote do IPBan (-IpBanZipUrlFile) ignorado: IPBan ja instalado em $ipbanExe" }
    Write-Log "Companion: $companionExe (solto=$($state.CompanionWasLoose), do zero=$($state.CompanionFresh))"

    # 2. ACL antes de qualquer binario ser trocado, extraido ou registrado como servico.
    # Do zero (exe ausente antes desta execucao): pasta ja existente com conteudo
    # alheio vai pro lado. Instalacao existente (Bruno): so dono + ACL, nada movido.
    if ($state.IpBanFresh -and -not $ipbanExeExisted) { [void](Move-AsideIfForeign $ipbanDirReal) }
    if (-not (Test-Path $ipbanDirReal)) { New-Item -ItemType Directory -Path $ipbanDirReal -Force | Out-Null }
    Protect-Dir $ipbanDirReal
    if ($state.IpBanFresh) { Set-Content -LiteralPath $freshMarker -Value (Get-Date -Format o) -Encoding ASCII }
    if ($state.CompanionFresh) { [void](Move-AsideIfForeign $companionDirReal) }
    if (-not (Test-Path $companionDirReal)) { New-Item -ItemType Directory -Path $companionDirReal -Force | Out-Null }
    if (-not $companionDirReal.StartsWith($ipbanDirReal + "\", [StringComparison]::OrdinalIgnoreCase)) { Protect-Dir $companionDirReal }

    # 3. Pacotes: validar tudo ANTES de parar qualquer coisa
    $stagingDir = $null
    if ($fetchIpBan -or $companionPkgGiven) {
        # staging dentro da pasta ja protegida, nome imprevisivel (C:\Windows\Temp
        # aceita pasta criada por usuario comum -> troca de DLL antes da copia)
        $stagingRoot = Join-Path $ipbanDirReal ("_staging-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $stagingRoot | Out-Null
    }
    if ($companionPkgGiven) {
        $stagingDir = Get-ValidatedPackage "CompanionAgent" $CompanionZipUrl $CompanionZipPath $CompanionZipSha256 $CompanionExeName @("CompanionAgent.dll", "CompanionAgent.runtimeconfig.json", "hostfxr.dll", "coreclr.dll")
    }
    if (-not $enroll -and $state.CompanionFresh) {
        # Companion do zero sem cadastro: o appsettings.json do pacote (sem token)
        # so serve se a maquina tiver COMPANIONAGENT_APITOKEN
        $pkgSettings = Join-Path $stagingDir "appsettings.json"
        $tokOk = if (Test-Path $pkgSettings) { Test-ApiToken $pkgSettings } else {
            -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable("COMPANIONAGENT_APITOKEN", "Machine")) }
        if (-not $tokOk) { throw "ApiToken vazio no pacote do CompanionAgent (nem COMPANIONAGENT_APITOKEN de maquina) -- use -EnrollFile" }
    }
    if ($fetchIpBan) {
        $ipbanStaging = Get-ValidatedPackage "IPBan" $ipbanPkg.Url $null $ipbanPkg.Sha $IpBanExeName @("DigitalRuby.IPBan.dll", "hostfxr.dll", "coreclr.dll", "ipban.config")
        # IPBan nao esta rodando (instalacao do zero): extrair direto na pasta final
        Copy-PackageFiles $ipbanStaging $ipbanDirReal @($OverrideFileName)
        Write-Log "pacote do IPBan extraido em $ipbanDirReal"
    }

    # 3b. Cadastro: monta o appsettings.json novo agora (falha aqui nao para nada);
    # grava no passo 4b, com o Companion parado.
    $newSettingsJson = $null
    if ($enroll) {
        $base = $null
        if (Test-Path $settings) { $base = $settings }
        elseif ($stagingDir -and (Test-Path (Join-Path $stagingDir "appsettings.json"))) { $base = Join-Path $stagingDir "appsettings.json" }
        $newSettingsJson = New-EnrolledSettingsJson $base $enroll $ipbanDirReal
    }

    # 3c. Override do IPBan (antes de subir o servico: o IPBan ja nasce com ele)
    $overrideOk = Set-IpBanOverride $ipbanDirReal

    # 4a. IPBan: parar (servico ou processo solto) e registrar servico
    $state.IpBanServiceCreated = -not (Get-Service $IpBanService -ErrorAction SilentlyContinue)
    Stop-SvcSafe $IpBanService
    Stop-LooseProcess $ipbanExe
    Register-AgentService $IpBanService "IPBan" "IPBan - bloqueio de brute force (RDP etc.) no Windows Firewall" $ipbanExe
    $state.IpBanStarted = $true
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
        if ($state.CompanionFresh) {
            Copy-PackageFiles $stagingDir $companionDirReal @("appsettings.json")
            Write-Log "pacote do CompanionAgent extraido em $companionDirReal"
        } else {
            # backup dentro da pasta protegida: o rollback copia ele de volta como binario SYSTEM
            $backup = Join-Path $ipbanDirReal "_backup-companion-$(Get-Date -Format yyyyMMdd-HHmmss)"
            Copy-Item -Path $companionDirReal -Destination $backup -Recurse -Force
            $state.CompanionBackup = $backup
            # copia do appsettings.json (com token) herdaria "Usuarios: leitura"
            $backupSettings = Join-Path $backup "appsettings.json"
            if (Test-Path -LiteralPath $backupSettings) { Protect-SecretFile $backupSettings }
            Write-Log "backup do CompanionAgent antigo em $backup"
            Copy-PackageFiles $stagingDir $companionDirReal @("appsettings.json")
            Write-Log "binarios novos copiados (appsettings.json preservado)"
        }
    }
    if ($newSettingsJson) {
        Write-Utf8FileAtomic $settings $newSettingsJson -Secret
        Write-Log "appsettings.json do Companion com o cadastro (CentralServerBaseUrl=$($enroll.CentralUrl), IpBanDirectory=$ipbanDirReal; token nao registrado em log)"
    } elseif (Test-Path -LiteralPath $settings) {
        # sem cadastro o arquivo nao muda, mas o token dentro dele tambem e segredo
        Protect-SecretFile $settings
    }
    if (Test-Path -LiteralPath $settings) { Write-Log "appsettings.json do Companion restrito a SYSTEM/Administradores" }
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
        # backups de execucoes anteriores a esta regra tem o token legivel por Usuarios
        Get-ChildItem -Path $ipbanDirReal -Directory -Filter "_backup-companion-*" | ForEach-Object {
            $bs = Join-Path $_.FullName "appsettings.json"
            if (Test-Path -LiteralPath $bs) {
                try { Protect-SecretFile $bs } catch { Write-Log "aviso: ACL do backup ${bs}: $($_.Exception.Message)" }
            }
        }
    }
    if (Test-Path -LiteralPath $freshMarker) { Remove-Item -LiteralPath $freshMarker -Force }

    $extra = ""
    if ($state.IpBanFresh) { $extra += " [instalado do zero]" }
    if (-not $overrideOk) { $extra += " (aviso: $OverrideFileName nao imposto, ver log)" }
    Write-Log "RESULT: OK IPBan e IPBanCompanion rodando como servico (auto, restart em falha)$extra"
    $exitCode = 0
}
catch {
    $err = $_
    Write-Log "ERRO: $($err.Exception.Message)"

    # Rollback 1 -- IPBan PRIMEIRO e isolado.
    try {
        if ($state.IpBanFresh) {
            # Do zero: a maquina nao tinha IPBan e continua sem (nem servico, nem
            # regra de firewall solta). Arquivos ficam no disco pra diagnostico.
            # Cada passo isolado; regras so depois do IPBan parado (senao ele recria).
            # qualquer servico IPBan aqui e desta instalacao ou sobra de Uninstall (1072)
            try { if ($state.IpBanServiceCreated -or (Get-Service $IpBanService -ErrorAction SilentlyContinue)) { [void](Remove-ServiceSafe $IpBanService) } } catch { Write-Log "rollback: $($_.Exception.Message)" }
            try { if ($ipbanExe -and (Test-Path $ipbanExe)) { Stop-LooseProcess $ipbanExe } } catch { Write-Log "rollback: $($_.Exception.Message)" }
            if ($state.IpBanStarted) { Remove-PrefixedFirewallRules }
            Write-Log "rollback: instalacao do zero desfeita (servico e regras $FirewallRulePrefix* removidos, arquivos mantidos)"
        } elseif (Test-SvcHealthy $IpBanService) {
            # Servico saudavel (novo ou antigo) e melhor que processo solto: mantem.
            Write-Log "rollback: servico $IpBanService saudavel (mesmo PID por 10s), mantido"
        } else {
            if (Get-Service $IpBanService -ErrorAction SilentlyContinue) {
                try { [void](Start-SvcSafe $IpBanService) } catch { Write-Log "rollback: $($_.Exception.Message)" }
            }
            if (-not (Test-SvcHealthy $IpBanService)) {
                if ($state.IpBanServiceCreated) {
                    [void](Remove-ServiceSafe $IpBanService)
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
        if (-not $state.IpBanFresh) {
            try { if ($ipbanExe -and (Get-ProcsByPath $ipbanExe).Count -eq 0) { Start-Loose $ipbanExe } } catch {}
        }
    }

    # Rollback 2 -- Companion, cada passo isolado (falha aqui nao afeta o IPBan)
    if ($state.CompanionTouched) {
        try { Stop-SvcSafe $CompanionService } catch { Write-Log "rollback: $($_.Exception.Message)" }
        try { if ($companionExe) { Stop-LooseProcess $companionExe } } catch { Write-Log "rollback: $($_.Exception.Message)" }
        if ($state.CompanionBackup -and (Test-Path $state.CompanionBackup)) {
            try {
                # appsettings.json fica: sem cadastro ele e identico ao do backup; com
                # cadastro, o token novo e o unico que o central conhece agora.
                Copy-PackageFiles $state.CompanionBackup $companionDirReal @("appsettings.json")
                Write-Log "rollback: binarios antigos do CompanionAgent restaurados"
            } catch { Write-Log "ERRO restaurando CompanionAgent: $($_.Exception.Message)" }
        }
        try {
            if ($state.CompanionServiceCreated) {
                [void](Remove-ServiceSafe $CompanionService)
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
    Remove-SensitiveInputs
    if ($gotMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
