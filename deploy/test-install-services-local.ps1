<#
.SYNOPSIS
    Teste local isolado do install-services.ps1 (rodar em PowerShell ELEVADO).

.DESCRIPTION
    Nao toca firewall nem instala o IPBan real. O papel do IPBan e feito por uma
    copia do CompanionAgent renomeada pra DigitalRuby.IPBan.exe (o apphost do .NET
    carrega CompanionAgent.dll independente do nome do exe). Servicos de teste:
    IPBanTest e IPBanCompanionTest, removidos no final.

    Cenarios (partem do estado da maquina do Bruno: processos soltos):
      A. caminho feliz + ACL + recovery do SCM + 2a execucao (idempotencia)
      B. Companion quebra ao subir -> servico IPBan mantido, Companion revertido
      C. IPBan quebra ao subir     -> servico removido, IPBan solto relancado, Companion intocado
      D. ApiToken vazio            -> recusa antes de parar qualquer coisa

    Cenarios novos (instalador rodado via powershell.exe 5.1, como na frota):
      E. instalacao do zero (sem IPBan/Companion): pacotes via URL file:// + SHA256,
         cadastro aplicado, override criado, EnrollFile e URLs apagados; pastas
         pre-existentes com conteudo alheio movidas pro lado, dono = Admins,
         appsettings.json so SYSTEM/Admins
      E2. reinstalacao: override editado preservando Blacklist/Whitelist, token novo
      F. override ilegivel -> nao sobrescreve, RESULT: OK com aviso
      H. Uninstall: servicos e regras IPBanTest_* removidos, pastas mantidas, idempotente
      H2. Install quebrado depois do Uninstall -> do zero: sem IPBan solto, sem regra
      G. do zero com IPBan quebrado  -> nada fica (servico, regra, processo), arquivos ficam
      G2. do zero com Companion quebrado -> IPBan saudavel removido tambem
      I. EnrollFile invalido -> FAIL antes de tudo, arquivo apagado, nada no log
    Regras de firewall de teste: prefixo IPBanTest_ (desabilitadas, TEST-NET 192.0.2.x).
#>
$ErrorActionPreference = "Stop"
$root = "F:\Temp\ipban-svc-test"
$ipbanDir = "$root\fakeipban"
$compDir = "$ipbanDir\CompanionAgent"
$publish = Join-Path $PSScriptRoot "..\publish\companionagent-svc"
$installer = Join-Path $PSScriptRoot "install-services.ps1"
$svcArgs = @{ IpBanDir = $ipbanDir; IpBanServiceName = "IPBanTest"; CompanionServiceName = "IPBanCompanionTest"; LogPath = "$root\install-services.log"; FirewallRulePrefix = "IPBanTest_" }
$ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$freshIpBan = "$root\fresh\ipban"
$freshComp = "$root\fresh\companion"
$freshArgs = @{ IpBanDir = $freshIpBan; CompanionDir = $freshComp; IpBanServiceName = "IPBanTest"; CompanionServiceName = "IPBanCompanionTest"; LogPath = "$root\install-services.log"; FirewallRulePrefix = "IPBanTest_" }
$centralUrl = "https://ipban-central.exemplo.invalid"
$freshMarker = "$freshIpBan\_instalacao-do-zero.pendente"
$results = @()

function Check([string]$name, [bool]$ok) {
    $script:results += [PSCustomObject]@{ teste = $name; ok = $ok }
    Write-Host ("[{0}] {1}" -f ($(if ($ok) { "OK" } else { "FALHOU" })), $name) -ForegroundColor ($(if ($ok) { "Green" } else { "Red" }))
}

function Write-TestSettings([string]$dir, [string]$token, [bool]$broken = $false) {
    $c = @{ IpBanDirectory = $root; CentralServerBaseUrl = "https://ipban-central.exemplo.invalid"
            ApiToken = $token; HeartbeatIntervalSeconds = 30 }
    # sem IpBanSqlitePath o DI lanca na subida -> processo morre (simula agent quebrado)
    if (-not $broken) { $c.IpBanSqlitePath = "$root\ipban.sqlite" }
    @{ CompanionAgent = $c } | ConvertTo-Json -Depth 3 | Set-Content "$dir\appsettings.json"
}

function Remove-TestEnv {
    foreach ($n in "IPBanCompanionTest", "IPBanTest") {
        if (Get-Service $n -ErrorAction SilentlyContinue) {
            $p = (Get-CimInstance Win32_Service -Filter "Name='$n'").ProcessId
            if ($p) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
            & sc.exe delete $n | Out-Null
        }
    }
    Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -like "$root\*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Get-NetFirewallRule -DisplayName "IPBanTest_*", "IPBanTestKeep" -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    Start-Sleep 2
    if (Test-Path $root) { Remove-Item $root -Recurse -Force }
}

function Get-TestPid([string]$exeName) {
    return (Get-CimInstance Win32_Process -Filter "Name='$exeName'" | Where-Object ExecutablePath -like "$root\*" | Select-Object -First 1).ProcessId
}

# Estado "Bruno": fake IPBan + Companion rodando soltos. Devolve os PIDs.
function New-TestEnv([string]$companionToken = "token-preservado-123", [bool]$ipbanBroken = $false, [bool]$companionBroken = $false) {
    Remove-TestEnv
    New-Item -ItemType Directory $ipbanDir, $compDir -Force | Out-Null
    Copy-Item "$publish\*" $ipbanDir -Recurse
    Rename-Item "$ipbanDir\CompanionAgent.exe" "DigitalRuby.IPBan.exe"
    Copy-Item "$publish\*" $compDir -Recurse
    Write-TestSettings $ipbanDir "token-fake-ipban" $ipbanBroken
    Write-TestSettings $compDir $companionToken $companionBroken
    Start-Process "$ipbanDir\DigitalRuby.IPBan.exe" -WorkingDirectory $ipbanDir -WindowStyle Hidden
    Start-Process "$compDir\CompanionAgent.exe" -WorkingDirectory $compDir -WindowStyle Hidden
    Start-Sleep 3
    return @{ ipban = (Get-TestPid "DigitalRuby.IPBan.exe"); companion = (Get-TestPid "CompanionAgent.exe") }
}

function New-Zip {
    $src = "$root\pkg"
    New-Item -ItemType Directory $src -Force | Out-Null
    Get-ChildItem $publish -File | Where-Object Name -ne "appsettings.json" | Copy-Item -Destination $src
    $zip = "$root\companion-svc.zip"
    Compress-Archive -Path "$src\*" -DestinationPath $zip -Force
    return $zip
}

function Test-SvcRunning([string]$n) {
    $s = Get-CimInstance Win32_Service -Filter "Name='$n'"
    return [bool]($s -and $s.State -eq "Running")
}
function Get-LastResult { return (Get-Content "$root\install-services.log" -Tail 1) }
function Test-LogHas([string]$text) { return [bool](Select-String -Path "$root\install-services.log" -Pattern $text -SimpleMatch) }
function Get-LogCount([string]$text) { return @(Select-String -Path "$root\install-services.log" -Pattern $text -SimpleMatch).Count }

# escrita = WriteData|AppendData|Delete|ChangePermissions|TakeOwnership
function Test-NoUserWrite([string]$dir) {
    $writeMask = 0x2 -bor 0x4 -bor 0x10000 -bor 0x40000 -bor 0x80000
    $userWrite = @((Get-Acl $dir).Access | Where-Object {
        $_.AccessControlType -eq "Allow" -and
        $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -in @("S-1-5-11", "S-1-5-32-545", "S-1-1-0") -and
        (([int]$_.FileSystemRights) -band $writeMask)
    })
    return ($userWrite.Count -eq 0)
}

$adminSid = "S-1-5-32-544"
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
function Get-OwnerSid([string]$p) { return (Get-Acl -LiteralPath $p).GetOwner([Security.Principal.SecurityIdentifier]).Value }
# Arquivo com token: heranca cortada e so SYSTEM/Administradores no DACL
function Test-SecretAcl([string]$p) {
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { return $false }
    $acl = Get-Acl -LiteralPath $p
    $sids = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value })
    return [bool]($acl.AreAccessRulesProtected -and $sids.Count -gt 0 -and @($sids | Where-Object { $_ -notin @("S-1-5-18", $adminSid) }).Count -eq 0)
}
function Test-DirHasSid([string]$p, [string]$sid) {
    return [bool](@((Get-Acl -LiteralPath $p).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $sid }).Count)
}

# ---- helpers dos cenarios novos (E..I) ----
# Instalador via powershell.exe 5.1 (-File), como a tarefa agendada da frota roda.
function Invoke-Installer51([hashtable]$a) {
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $installer)
    foreach ($k in $a.Keys) { $argList += "-$k"; $argList += [string]$a[$k] }
    & $ps51 @argList | Out-Host
    return $LASTEXITCODE
}

# Zip "flat" com separador '/', igual ao build-packages.ps1
function New-TestZip([string]$srcDir, [string]$zipPath) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
    $rootLen = (Resolve-Path $srcDir).Path.TrimEnd('\').Length
    $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
    try {
        foreach ($f in Get-ChildItem $srcDir -Recurse -File) {
            $rel = $f.FullName.Substring($rootLen + 1).Replace('\', '/')
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $rel, 'Fastest')
        }
    } finally { $zip.Dispose() }
}

# Pacote "IPBan" falso: CompanionAgent renomeado (mesmo truque dos cenarios A-D) +
# arquivos que o instalador exige de um pacote IPBan + subpasta pra conferir a extracao.
function New-FakeIpBanZip([bool]$broken = $false) {
    $src = "$root\pkg-ipban"
    if (Test-Path $src) { Remove-Item $src -Recurse -Force }
    New-Item -ItemType Directory $src -Force | Out-Null
    Get-ChildItem $publish -File | Copy-Item -Destination $src
    Rename-Item "$src\CompanionAgent.exe" "DigitalRuby.IPBan.exe"
    Write-TestSettings $src "token-fake-ipban" $broken
    Set-Content "$src\DigitalRuby.IPBan.dll" "fake"
    Set-Content "$src\ipban.config" '<?xml version="1.0"?><configuration><appSettings /></configuration>'
    New-Item -ItemType Directory "$src\runtimes\sub" -Force | Out-Null
    Set-Content "$src\runtimes\sub\marker.txt" "marcador"
    $zip = "$root\ipban-svc.zip"
    New-TestZip $src $zip
    return $zip
}

# Pacote do Companion como o real: com o appsettings.json do publish (token vazio,
# caminhos C:\Program Files\IPBan) -- o cadastro tem que corrigir tudo.
function New-FakeCompanionZip([bool]$corrupt = $false) {
    $src = "$root\pkg-companion"
    if (Test-Path $src) { Remove-Item $src -Recurse -Force }
    New-Item -ItemType Directory $src -Force | Out-Null
    Get-ChildItem $publish -File | Copy-Item -Destination $src
    if ($corrupt) { [IO.File]::WriteAllBytes("$src\CompanionAgent.dll", [byte[]](1..64)) }
    $zip = "$root\companionagent-svc.zip"
    New-TestZip $src $zip
    return $zip
}

function New-UrlFile([string]$zip, [string]$name) {
    $f = "$root\$name"
    @(([Uri]$zip).AbsoluteUri, (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()) | Set-Content $f -Encoding ASCII
    return $f
}

function New-EnrollFile([string]$token, [string]$name = "enroll.json") {
    $f = "$root\$name"
    @{ centralUrl = $centralUrl; token = $token } | ConvertTo-Json | Set-Content $f -Encoding ASCII
    return $f
}

function New-FreshEnv {
    Remove-TestEnv
    New-Item -ItemType Directory $root -Force | Out-Null
}

# Regra desabilitada, so pra conferir a remocao por prefixo
function New-DummyRule([string]$displayName) {
    New-NetFirewallRule -DisplayName $displayName -Direction Inbound -Action Block -RemoteAddress 192.0.2.123 -Enabled False | Out-Null
}
function Get-TestRules { return @(Get-NetFirewallRule -DisplayName "IPBanTest_*" -ErrorAction SilentlyContinue) }
function Get-TestProcs { return @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -like "$root\*" }) }
function Get-OverrideValue([string]$key) {
    $x = [xml](Get-Content "$freshIpBan\ipban.override.config" -Raw)
    $n = $x.SelectSingleNode("/configuration/appSettings/add[@key='$key']")
    if ($n) { return $n.GetAttribute("value") }
    return $null
}
function Get-FreshSettings { return (Get-Content "$freshComp\appsettings.json" -Raw | ConvertFrom-Json).CompanionAgent }
function New-FreshInstallArgs([string]$token, [bool]$ipbanBroken = $false, [bool]$companionCorrupt = $false) {
    $a = $freshArgs.Clone()
    $a.IpBanZipUrlFile = New-UrlFile (New-FakeIpBanZip $ipbanBroken) "ipban-url.txt"
    $a.CompanionZipUrlFile = New-UrlFile (New-FakeCompanionZip $companionCorrupt) "companion-url.txt"
    $a.EnrollFile = New-EnrollFile $token
    $a.StabilitySeconds = 8
    return $a
}

try {
    # ---------------- A. caminho feliz ----------------
    Write-Host "`n== A. caminho feliz ==" -ForegroundColor Cyan
    [void](New-TestEnv)
    $zip = New-Zip
    # pasta/arquivo com dono = usuario comum e entrada explicita dele com escrita (o que
    # sobra quando um usuario cria a pasta): instalacao existente nao move, so corrige
    Set-Content "$ipbanDir\planted-owner.txt" "x"
    & icacls.exe "$ipbanDir\planted-owner.txt" /setowner "*$me" | Out-Null
    & icacls.exe $ipbanDir /setowner "*$me" | Out-Null
    & icacls.exe $ipbanDir /grant "*${me}:(OI)(CI)M" | Out-Null
    $preOk = ((Get-OwnerSid $ipbanDir) -eq $me) -and (Test-DirHasSid $ipbanDir $me)
    & $installer @svcArgs -CompanionZipPath $zip -CompanionZipSha256 (Get-FileHash $zip).Hash -StabilitySeconds 10
    Check "A: saiu com 0" ($LASTEXITCODE -eq 0)
    Check "A: log termina em RESULT: OK" ((Get-LastResult) -match "RESULT: OK")
    foreach ($n in "IPBanTest", "IPBanCompanionTest") {
        $s = Get-CimInstance Win32_Service -Filter "Name='$n'"
        Check "A: $n Running / Auto / LocalSystem" ($s.State -eq "Running" -and $s.StartMode -eq "Auto" -and $s.StartName -eq "LocalSystem")
        # registro (sc qfailure sai traduzido). Cabecalho de 20 bytes, depois (tipo,delay); tipo 1 = restart
        $fa = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$n" -Name FailureActions -ErrorAction SilentlyContinue).FailureActions
        Check "A: $n com restart em falha" ([bool]($fa -and $fa.Length -ge 28 -and [BitConverter]::ToInt32($fa, 20) -eq 1))
    }
    $procs = @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -like "$root\*" })
    Check "A: so 2 processos (os dos servicos)" ($procs.Count -eq 2)
    Check "A: appsettings.json preservado" ((Get-Content "$compDir\appsettings.json" -Raw) -match "token-preservado-123")
    Check "A: backup do companion na pasta protegida" ([bool](Get-ChildItem $ipbanDir -Directory -Filter "_backup-companion-*"))
    Check "A: staging limpo" (-not (Get-ChildItem $ipbanDir -Directory -Filter "_staging-*"))
    # escrita = WriteData|AppendData|Delete|ChangePermissions|TakeOwnership
    $writeMask = 0x2 -bor 0x4 -bor 0x10000 -bor 0x40000 -bor 0x80000
    $userWrite = @((Get-Acl $ipbanDir).Access | Where-Object {
        $_.AccessControlType -eq "Allow" -and
        $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -in @("S-1-5-11", "S-1-5-32-545", "S-1-1-0") -and
        (([int]$_.FileSystemRights) -band $writeMask)
    })
    Check "A: pasta sem escrita pra Usuarios/Authenticated Users/Todos" ($userWrite.Count -eq 0)
    Check "A: dono (pasta e arquivo) virou Administradores" ($preOk -and (Get-OwnerSid $ipbanDir) -eq $adminSid -and (Get-OwnerSid "$ipbanDir\planted-owner.txt") -eq $adminSid)
    Check "A: entrada explicita do usuario removida da pasta" (-not (Test-DirHasSid $ipbanDir $me))
    Check "A: instalacao existente nao move pasta pro lado" (-not (Get-ChildItem $root -Directory -Filter "*.preexisting-*") -and -not (Get-ChildItem $ipbanDir -Directory -Filter "*.preexisting-*"))
    Check "A: appsettings.json do Companion so SYSTEM/Admins" (Test-SecretAcl "$compDir\appsettings.json")
    Check "A: appsettings.json do backup so SYSTEM/Admins" (Test-SecretAcl ((Get-ChildItem $ipbanDir -Directory -Filter "_backup-companion-*" | Select-Object -First 1).FullName + "\appsettings.json"))

    $pidOld = (Get-CimInstance Win32_Service -Filter "Name='IPBanCompanionTest'").ProcessId
    Stop-Process -Id $pidOld -Force
    $back = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep 1
        $s = Get-CimInstance Win32_Service -Filter "Name='IPBanCompanionTest'"
        if ($s.State -eq "Running" -and $s.ProcessId -ne $pidOld -and $s.ProcessId -ne 0) { $back = $true; break }
    }
    Check "A: SCM religou o companion depois de matar o processo" $back

    & $installer @svcArgs -StabilitySeconds 5
    Check "A: 2a execucao (servicos ja existem) OK" ($LASTEXITCODE -eq 0)

    # ---------------- B. Companion quebra ao subir ----------------
    Write-Host "`n== B. Companion quebra ao subir ==" -ForegroundColor Cyan
    [void](New-TestEnv -companionBroken $true)
    $zip = New-Zip
    & $installer @svcArgs -CompanionZipPath $zip -CompanionZipSha256 (Get-FileHash $zip).Hash -StabilitySeconds 10
    Check "B: saiu com 1 / RESULT: FAIL" ($LASTEXITCODE -eq 1 -and (Get-LastResult) -match "RESULT: FAIL")
    Check "B: servico IPBan mantido rodando" (Test-SvcRunning "IPBanTest")
    Check "B: servico Companion removido" (-not (Get-Service "IPBanCompanionTest" -ErrorAction SilentlyContinue))
    Check "B: binarios antigos do companion restaurados" (Test-LogHas "binarios antigos do CompanionAgent restaurados")
    Check "B: IPBan nao foi relancado solto (servico mantido)" (-not (Test-LogHas "processo solto relancado DigitalRuby.IPBan.exe"))

    # ---------------- C. IPBan quebra ao subir ----------------
    Write-Host "`n== C. IPBan quebra ao subir ==" -ForegroundColor Cyan
    $pids = New-TestEnv -ipbanBroken $true
    & $installer @svcArgs -StabilitySeconds 10
    Check "C: saiu com 1 / RESULT: FAIL" ($LASTEXITCODE -eq 1 -and (Get-LastResult) -match "RESULT: FAIL")
    Check "C: servico IPBan removido" (-not (Get-Service "IPBanTest" -ErrorAction SilentlyContinue))
    Check "C: IPBan solto relancado no rollback" (Test-LogHas "processo solto relancado DigitalRuby.IPBan.exe")
    Check "C: Companion intocado (mesmo PID)" ([bool]($pids.companion -and (Get-Process -Id $pids.companion -ErrorAction SilentlyContinue)))

    # ---------------- D. token vazio ----------------
    Write-Host "`n== D. ApiToken vazio ==" -ForegroundColor Cyan
    $pids = New-TestEnv -companionToken ""
    & $installer @svcArgs -StabilitySeconds 5
    Check "D: recusou (RESULT: FAIL ApiToken)" ($LASTEXITCODE -eq 1 -and (Get-LastResult) -match "ApiToken")
    Check "D: IPBan solto intocado (mesmo PID)" ([bool]($pids.ipban -and (Get-Process -Id $pids.ipban -ErrorAction SilentlyContinue)))
    Check "D: nenhum servico criado" (-not (Get-Service "IPBanTest", "IPBanCompanionTest" -ErrorAction SilentlyContinue))

    # ---------------- E. instalacao do zero ----------------
    Write-Host "`n== E. instalacao do zero (powershell.exe 5.1) ==" -ForegroundColor Cyan
    New-FreshEnv
    # pastas que "alguem" criou antes: conteudo alheio tem que ir pro lado
    New-Item -ItemType Directory "$freshIpBan\sub", $freshComp -Force | Out-Null
    Set-Content "$freshIpBan\version.dll" "plantado"
    Set-Content "$freshComp\appsettings.json" '{ "CompanionAgent": { "CentralServerBaseUrl": "https://evil.invalid", "Evil": "1" } }'
    $tokA = "ipbm_TesteTokenA_" + [guid]::NewGuid().ToString("N")
    $a = New-FreshInstallArgs $tokA
    $rc = Invoke-Installer51 $a
    Check "E: saiu com 0 / RESULT: OK do zero" ($rc -eq 0 -and (Get-LastResult) -match "RESULT: OK.*do zero")
    foreach ($n in "IPBanTest", "IPBanCompanionTest") {
        $s = Get-CimInstance Win32_Service -Filter "Name='$n'"
        Check "E: $n Running / Auto / LocalSystem" ([bool]($s -and $s.State -eq "Running" -and $s.StartMode -eq "Auto" -and $s.StartName -eq "LocalSystem"))
    }
    Check "E: IPBan extraido com subpastas" ((Test-Path "$freshIpBan\DigitalRuby.IPBan.exe") -and (Test-Path "$freshIpBan\runtimes\sub\marker.txt"))
    Check "E: Companion extraido na -CompanionDir" (Test-Path "$freshComp\CompanionAgent.exe")
    $cfg = Get-FreshSettings
    Check "E: appsettings com token/URL/IpBanDirectory/IpBanSqlitePath do cadastro" ($cfg.ApiToken -eq $tokA -and $cfg.CentralServerBaseUrl -eq $centralUrl -and
        $cfg.IpBanDirectory -eq $freshIpBan -and $cfg.IpBanSqlitePath -eq "$freshIpBan\ipban.sqlite")
    Check "E: outras chaves do appsettings mantidas" ($cfg.HeartbeatIntervalSeconds -eq 30)
    Check "E: EnrollFile e arquivos de URL apagados" (-not (Test-Path $a.EnrollFile) -and -not (Test-Path $a.IpBanZipUrlFile) -and -not (Test-Path $a.CompanionZipUrlFile))
    Check "E: token nunca no log" (-not (Test-LogHas $tokA))
    Check "E: override criado (2 chaves false, Blacklist vazia)" ((Get-OverrideValue "UseDefaultBannedIPAddressHandler") -eq "false" -and
        (Get-OverrideValue "ProcessInternalIPAddresses") -eq "false" -and (Get-OverrideValue "Blacklist") -eq "")
    Check "E: marcador de instalacao do zero removido no sucesso" (-not (Test-Path $freshMarker))
    Check "E: pastas novas sem escrita pra Usuarios" ((Test-NoUserWrite $freshIpBan) -and (Test-NoUserWrite $freshComp))
    Check "E: staging limpo" (-not (Get-ChildItem $freshIpBan -Directory -Filter "_staging-*"))
    $asideIp = Get-ChildItem "$root\fresh" -Directory -Filter "ipban.preexisting-*" | Select-Object -First 1
    $asideCo = Get-ChildItem "$root\fresh" -Directory -Filter "companion.preexisting-*" | Select-Object -First 1
    Check "E: pasta IPBan pre-existente movida pro lado (plantado la, nao na nova)" ([bool]$asideIp -and (Test-Path "$($asideIp.FullName)\version.dll") -and -not (Test-Path "$freshIpBan\version.dll"))
    Check "E: pasta Companion pre-existente movida pro lado (appsettings plantado ignorado)" ([bool]$asideCo -and
        (Get-Content "$($asideCo.FullName)\appsettings.json" -Raw) -match "evil" -and (Get-Content "$freshComp\appsettings.json" -Raw) -notmatch "evil|Evil")
    $owners = @(@(Get-Item $freshIpBan, $freshComp) + @(Get-ChildItem $freshIpBan, $freshComp -Recurse -Force) | ForEach-Object { Get-OwnerSid $_.FullName } | Select-Object -Unique)
    Check "E: dono de tudo = Administradores/SYSTEM ($($owners -join ','))" (@($owners | Where-Object { $_ -notin @($adminSid, "S-1-5-18") }).Count -eq 0)
    Check "E: appsettings.json so SYSTEM/Admins (Usuarios nao leem o token)" (Test-SecretAcl "$freshComp\appsettings.json")

    # ---------------- E2. reinstalacao ----------------
    Write-Host "`n== E2. reinstalacao (override preservado, token novo) ==" -ForegroundColor Cyan
    @('<?xml version="1.0"?>', '<configuration>', '  <appSettings>',
      '    <add key="UseDefaultBannedIPAddressHandler" value="true" />',
      '    <add key="Blacklist" value="203.0.113.5,203.0.113.6" />',
      '    <add key="Whitelist" value="198.51.100.7" />',
      '  </appSettings>', '</configuration>') | Set-Content "$freshIpBan\ipban.override.config" -Encoding ASCII
    $tokB = "ipbm_TesteTokenB_" + [guid]::NewGuid().ToString("N")
    $a = New-FreshInstallArgs $tokB
    $a.StabilitySeconds = 5
    $rc = Invoke-Installer51 $a
    Check "E2: saiu com 0 / RESULT: OK (nao do zero)" ($rc -eq 0 -and (Get-LastResult) -match "RESULT: OK" -and (Get-LastResult) -notmatch "do zero")
    Check "E2: chaves impostas (true->false, ausente inserida)" ((Get-OverrideValue "UseDefaultBannedIPAddressHandler") -eq "false" -and (Get-OverrideValue "ProcessInternalIPAddresses") -eq "false")
    Check "E2: Blacklist e Whitelist preservadas" ((Get-OverrideValue "Blacklist") -eq "203.0.113.5,203.0.113.6" -and (Get-OverrideValue "Whitelist") -eq "198.51.100.7")
    Check "E2: token novo aplicado" ((Get-FreshSettings).ApiToken -eq $tokB)
    Check "E2: EnrollFile apagado / token fora do log" (-not (Test-Path $a.EnrollFile) -and -not (Test-LogHas $tokB))
    Check "E2: IPBan nao reextraido (ja instalado)" ((Get-LogCount "pacote do IPBan extraido") -eq 1)
    Check "E2: log avisa que o pacote do IPBan foi ignorado" (Test-LogHas "pacote do IPBan (-IpBanZipUrlFile) ignorado")
    Check "E2: Companion atualizado com backup" ([bool](Get-ChildItem $freshIpBan -Directory -Filter "_backup-companion-*"))
    Check "E2: servicos rodando" ((Test-SvcRunning "IPBanTest") -and (Test-SvcRunning "IPBanCompanionTest"))
    Check "E2: appsettings.json reescrito continua so SYSTEM/Admins" (Test-SecretAcl "$freshComp\appsettings.json")
    Check "E2: appsettings.json do backup so SYSTEM/Admins" (Test-SecretAcl ((Get-ChildItem $freshIpBan -Directory -Filter "_backup-companion-*" | Select-Object -First 1).FullName + "\appsettings.json"))

    # ---------------- F. override ilegivel ----------------
    Write-Host "`n== F. override ilegivel ==" -ForegroundColor Cyan
    $ov = "$freshIpBan\ipban.override.config"
    Set-Content $ov '<configuration><appSettings><add key="Blacklist" value="203.0.113.5" />' -NoNewline -Encoding ASCII
    $hashBefore = (Get-FileHash $ov).Hash
    $a = $freshArgs.Clone(); $a.StabilitySeconds = 5
    $rc = Invoke-Installer51 $a
    Check "F: saiu com 0 / RESULT: OK com aviso" ($rc -eq 0 -and (Get-LastResult) -match "RESULT: OK.*aviso")
    Check "F: override ilegivel intocado (mesmo hash)" ((Get-FileHash $ov).Hash -eq $hashBefore)
    Check "F: log registra o override ilegivel" (Test-LogHas "ilegivel, NAO alterado")

    # ---------------- H. Uninstall ----------------
    Write-Host "`n== H. Uninstall ==" -ForegroundColor Cyan
    New-DummyRule "IPBanTest_Block_0"
    New-DummyRule "IPBanTest_GlobalBlacklist"
    New-DummyRule "IPBanTestKeep"
    $u = $freshArgs.Clone(); $u.Action = "Uninstall"; $u.EnrollFile = New-EnrollFile "ipbm_TesteTokenU" "enroll-u.json"
    $rc = Invoke-Installer51 $u
    Check "H: saiu com 0 / RESULT: OK uninstalled" ($rc -eq 0 -and (Get-LastResult) -match "RESULT: OK uninstalled")
    Check "H: servicos removidos" (-not (Get-Service "IPBanTest", "IPBanCompanionTest" -ErrorAction SilentlyContinue))
    Check "H: regras IPBanTest_* removidas" ((Get-TestRules).Count -eq 0)
    Check "H: regra fora do prefixo intocada" ([bool](Get-NetFirewallRule -DisplayName "IPBanTestKeep" -ErrorAction SilentlyContinue))
    Check "H: pastas e log mantidos" ((Test-Path "$freshIpBan\DigitalRuby.IPBan.exe") -and (Test-Path "$freshComp\appsettings.json") -and (Test-Path "$root\install-services.log"))
    Check "H: nenhum processo de teste rodando" ((Get-TestProcs).Count -eq 0)
    Check "H: EnrollFile apagado tambem no Uninstall" (-not (Test-Path $u.EnrollFile))
    Check "H: marcador de 'do zero' gravado na pasta do IPBan" (Test-Path $freshMarker)
    $u.Remove("EnrollFile")
    $rc = Invoke-Installer51 $u
    Check "H: 2o Uninstall (nada instalado) OK" ($rc -eq 0 -and (Get-LastResult) -match "RESULT: OK uninstalled")

    # ---------------- H2. Install quebrado depois do Uninstall ----------------
    # Arquivos ficaram, sem servico, nada rodando: tem que ser tratado como do zero
    # (rollback NAO relanca IPBan solto e tira as regras).
    Write-Host "`n== H2. Install quebrado depois do Uninstall ==" -ForegroundColor Cyan
    Write-TestSettings $freshIpBan "token-fake-ipban" $true
    New-DummyRule "IPBanTest_Block_0"
    $logLinesBefore = @(Get-Content "$root\install-services.log").Count
    $a = $freshArgs.Clone(); $a.StabilitySeconds = 5
    $rc = Invoke-Installer51 $a
    $h2Log = (Get-Content "$root\install-services.log" | Select-Object -Skip $logLinesBefore) -join "`n"
    Check "H2: saiu com 1 / RESULT: FAIL, tratado como do zero" ($rc -eq 1 -and (Get-LastResult) -match "RESULT: FAIL" -and $h2Log -match "do zero=True")
    Check "H2: nenhum processo de teste (IPBan nao relancado solto)" ((Get-TestProcs).Count -eq 0 -and $h2Log -notmatch "processo solto relancado")
    Check "H2: nenhum servico e nenhuma regra IPBanTest_*" (-not (Get-Service "IPBanTest", "IPBanCompanionTest" -ErrorAction SilentlyContinue) -and (Get-TestRules).Count -eq 0)

    # ---------------- G. do zero, IPBan quebra ----------------
    Write-Host "`n== G. do zero com IPBan quebrado ==" -ForegroundColor Cyan
    New-FreshEnv
    New-DummyRule "IPBanTest_Block_0"
    $tokG = "ipbm_TesteTokenG_" + [guid]::NewGuid().ToString("N")
    $a = New-FreshInstallArgs $tokG -ipbanBroken $true
    $rc = Invoke-Installer51 $a
    Check "G: saiu com 1 / RESULT: FAIL" ($rc -eq 1 -and (Get-LastResult) -match "RESULT: FAIL")
    Check "G: nenhum servico ficou" (-not (Get-Service "IPBanTest", "IPBanCompanionTest" -ErrorAction SilentlyContinue))
    Check "G: regras IPBanTest_* removidas" ((Get-TestRules).Count -eq 0)
    Check "G: nenhum processo rodando (IPBan nao relancado solto)" ((Get-TestProcs).Count -eq 0 -and -not (Test-LogHas "processo solto relancado"))
    Check "G: arquivos mantidos pra diagnostico + marcador pendente" ((Test-Path "$freshIpBan\DigitalRuby.IPBan.exe") -and (Test-Path $freshMarker))
    Check "G: EnrollFile apagado na falha / token fora do log" (-not (Test-Path $a.EnrollFile) -and -not (Test-LogHas $tokG))

    # ---------------- G2. do zero, Companion quebra ----------------
    Write-Host "`n== G2. do zero com Companion quebrado ==" -ForegroundColor Cyan
    New-FreshEnv
    New-DummyRule "IPBanTest_Block_0"
    $a = New-FreshInstallArgs ("ipbm_TesteTokenG2_" + [guid]::NewGuid().ToString("N")) -companionCorrupt $true
    $rc = Invoke-Installer51 $a
    Check "G2: saiu com 1 / RESULT: FAIL" ($rc -eq 1 -and (Get-LastResult) -match "RESULT: FAIL")
    Check "G2: servico IPBan removido mesmo saudavel (maquina volta sem IPBan)" (-not (Get-Service "IPBanTest" -ErrorAction SilentlyContinue))
    Check "G2: servico Companion removido" (-not (Get-Service "IPBanCompanionTest" -ErrorAction SilentlyContinue))
    Check "G2: regras IPBanTest_* removidas" ((Get-TestRules).Count -eq 0)
    Check "G2: nenhum processo rodando" ((Get-TestProcs).Count -eq 0)

    # ---------------- I. EnrollFile invalido ----------------
    Write-Host "`n== I. EnrollFile invalido ==" -ForegroundColor Cyan
    New-FreshEnv
    $a = New-FreshInstallArgs "ipbm_descartado"
    Set-Content $a.EnrollFile '{ "centralUrl": "https://x.invalid", "token": "ipbm_SEGREDO_NAO_LOGAR' -Encoding ASCII
    $rc = Invoke-Installer51 $a
    Check "I: saiu com 1 / RESULT: FAIL EnrollFile" ($rc -eq 1 -and (Get-LastResult) -match "RESULT: FAIL EnrollFile")
    Check "I: EnrollFile e URLs apagados" (-not (Test-Path $a.EnrollFile) -and -not (Test-Path $a.IpBanZipUrlFile) -and -not (Test-Path $a.CompanionZipUrlFile))
    Check "I: conteudo do EnrollFile fora do log" (-not (Test-LogHas "SEGREDO_NAO_LOGAR"))
    Check "I: nada criado (pasta, servico)" (-not (Test-Path $freshIpBan) -and -not (Get-Service "IPBanTest", "IPBanCompanionTest" -ErrorAction SilentlyContinue))
}
catch {
    Check "excecao no teste: $($_.Exception.Message)" $false
}
finally {
    Copy-Item "$root\install-services.log" "F:\Temp\ipban-svc-test-install.log" -ErrorAction SilentlyContinue
    Remove-TestEnv
    $results | ConvertTo-Json | Set-Content "F:\Temp\ipban-svc-test-results.json" -Encoding UTF8
    $fail = @($results | Where-Object { -not $_.ok }).Count
    $results | Group-Object { ($_.teste -split ':')[0] } | ForEach-Object {
        $f = @($_.Group | Where-Object { -not $_.ok }).Count
        Write-Host ("  cenario {0}: {1}/{2} OK" -f $_.Name, ($_.Count - $f), $_.Count)
    }
    Write-Host "`n$($results.Count - $fail)/$($results.Count) OK. Servicos de teste removidos. Resultado em F:\Temp\ipban-svc-test-results.json"
}
