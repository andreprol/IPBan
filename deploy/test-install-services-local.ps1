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
#>
$ErrorActionPreference = "Stop"
$root = "F:\Temp\ipban-svc-test"
$ipbanDir = "$root\fakeipban"
$compDir = "$ipbanDir\CompanionAgent"
$publish = Join-Path $PSScriptRoot "..\publish\companionagent-svc"
$installer = Join-Path $PSScriptRoot "install-services.ps1"
$svcArgs = @{ IpBanDir = $ipbanDir; IpBanServiceName = "IPBanTest"; CompanionServiceName = "IPBanCompanionTest"; LogPath = "$root\install-services.log" }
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

try {
    # ---------------- A. caminho feliz ----------------
    Write-Host "`n== A. caminho feliz ==" -ForegroundColor Cyan
    [void](New-TestEnv)
    $zip = New-Zip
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
}
catch {
    Check "excecao no teste: $($_.Exception.Message)" $false
}
finally {
    Copy-Item "$root\install-services.log" "F:\Temp\ipban-svc-test-install.log" -ErrorAction SilentlyContinue
    Remove-TestEnv
    $results | ConvertTo-Json | Set-Content "F:\Temp\ipban-svc-test-results.json" -Encoding UTF8
    $fail = @($results | Where-Object { -not $_.ok }).Count
    Write-Host "`n$($results.Count - $fail)/$($results.Count) OK. Servicos de teste removidos. Resultado em F:\Temp\ipban-svc-test-results.json"
}
