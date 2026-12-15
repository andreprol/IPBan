# build-packages.ps1
# Builds ipban-svc.zip and companionagent-svc.zip (flat layout, exe at zip root) under publish\.
# Run on the operator PC from anywhere. Exit 1 with reason on any failure.
# The packages never contain ipban.override.config or a machine token.

$ErrorActionPreference = 'Stop'
# Restore the operator's working folder on every exit (the build runs from the repo root).
$script:startDir = (Get-Location).Path

function Fail([string]$msg) {
    Write-Host "ERRO: $msg" -ForegroundColor Red
    Set-Location -LiteralPath $script:startDir
    exit 1
}

try {
    $repo = Split-Path -Parent $PSScriptRoot
    Set-Location $repo
    $pub = Join-Path $repo 'publish'
    New-Item -ItemType Directory -Force -Path $pub | Out-Null

    $ipbanDir = Join-Path $pub 'ipban-svc'
    $compDir  = Join-Path $pub 'companionagent-svc'
    foreach ($d in @($ipbanDir, $compDir)) {
        if (Test-Path $d) { Remove-Item -Recurse -Force $d }
    }

    Write-Host '== dotnet publish IPBan =='
    & dotnet publish IPBan/IPBan.csproj -c Release -r win-x64 --self-contained true -o $ipbanDir
    if ($LASTEXITCODE -ne 0) { Fail "dotnet publish IPBan falhou (exit $LASTEXITCODE)" }

    Write-Host '== dotnet publish CompanionAgent =='
    & dotnet publish CompanionAgent -c Release -r win-x64 --self-contained true -o $compDir
    if ($LASTEXITCODE -ne 0) { Fail "dotnet publish CompanionAgent falhou (exit $LASTEXITCODE)" }

    # --- stray old publish output ---
    # A leftover publish/ folder inside a project dir (e.g. CompanionAgent\publish\bruno-deploy,
    # gitignored) is swept into the output as Content by the SDK's **/*.json glob and would be
    # extracted on every machine. Drop it before zipping.
    foreach ($d in @($ipbanDir, $compDir)) {
        $stray = Join-Path $d 'publish'
        if (Test-Path $stray) {
            Remove-Item -Recurse -Force $stray
            Write-Host "removido (sobra de publish antigo dentro do projeto): $stray"
        }
    }
    # Only the root appsettings.json may ship: any other appsettings*.json (nested or
    # appsettings.<env>.json) could carry a token or override the root config.
    foreach ($d in @($ipbanDir, $compDir)) {
        $rootDir = (Resolve-Path $d).Path.TrimEnd('\')
        $extra = @(Get-ChildItem -Path $d -Recurse -File -Filter 'appsettings*.json' |
            Where-Object { -not ($_.Name -eq 'appsettings.json' -and $_.DirectoryName -eq $rootDir) })
        if ($extra.Count -gt 0) {
            Fail ("appsettings*.json fora da raiz no pacote: " + (($extra | ForEach-Object { $_.FullName.Substring($rootDir.Length + 1) }) -join ', '))
        }
    }

    # --- IPBan: exe must exist; no override config allowed ---
    if (-not (Test-Path (Join-Path $ipbanDir 'DigitalRuby.IPBan.exe'))) {
        Fail 'DigitalRuby.IPBan.exe nao encontrado em publish\ipban-svc'
    }
    Get-ChildItem -Path $ipbanDir -Recurse -File -Filter 'ipban.override.config' |
        ForEach-Object { Remove-Item -Force $_.FullName; Write-Host "removido: $($_.FullName)" }

    # --- CompanionAgent: exe must exist; appsettings must carry no token ---
    if (-not (Test-Path (Join-Path $compDir 'CompanionAgent.exe'))) {
        Fail 'CompanionAgent.exe nao encontrado em publish\companionagent-svc'
    }
    $appSettings = Join-Path $compDir 'appsettings.json'
    if (Test-Path $appSettings) {
        $json = Get-Content -Raw -Path $appSettings | ConvertFrom-Json
        $tok = $null
        if ($json.CompanionAgent) { $tok = $json.CompanionAgent.ApiToken }
        if ($tok -and ([string]$tok).Trim().Length -gt 0) {
            Fail 'appsettings.json do publish tem ApiToken preenchido; limpe CompanionAgent\appsettings.json antes de empacotar'
        }
    }
    Get-ChildItem -Path $compDir -Recurse -File -Filter 'appsettings.*.json' |
        Where-Object { $_.Name -ne 'appsettings.json' } |
        ForEach-Object {
            $t = $null
            try { $t = (Get-Content -Raw $_.FullName | ConvertFrom-Json).CompanionAgent.ApiToken } catch { }
            if ($t) { Fail "$($_.Name) contem ApiToken" }
        }

    # --- zip (flat, forward-slash entry names) ---
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    function New-FlatZip([string]$srcDir, [string]$zipPath) {
        if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
        $root = (Get-Item -LiteralPath $srcDir).FullName.TrimEnd('\')
        $zip = [System.IO.Compression.ZipFile]::Open($zipPath, 'Create')
        try {
            foreach ($f in Get-ChildItem -Path $root -Recurse -File) {
                $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $rel, 'Optimal')
            }
        } finally { $zip.Dispose() }
    }

    # Allowlist of the shipped zip: every entry must be a file of that publish output
    # (same relative path, nothing extra, nothing missing, no '..' or absolute path), and
    # json/config files are allowed ONLY as: <root>\*.deps.json, <root>\*.runtimeconfig.json
    # and the package's own root config (appsettings.json for the Companion, ipban.config
    # for IPBan). Anything else (nested appsettings, ipban.override.config, stray json
    # swept in by the SDK globs) fails the build: it would be extracted on every machine.
    function Test-ZipAllowlist([string]$zipPath, [string]$srcDir, [string]$rootConfig) {
        # Get-Item: mesmo formato de caminho do Get-ChildItem (nome 8.3 expandido)
        $root = (Get-Item -LiteralPath $srcDir).FullName.TrimEnd('\')
        $expected = @{}
        foreach ($f in Get-ChildItem -Path $root -Recurse -File) {
            $expected[$f.FullName.Substring($root.Length + 1).Replace('\', '/').ToLowerInvariant()] = $true
        }
        $bad = New-Object System.Collections.ArrayList
        $seen = @{}
        $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            foreach ($e in $zip.Entries) {
                $n = $e.FullName
                $k = $n.ToLowerInvariant()
                if ($n -match '(^|/)\.\.(/|$)' -or $n -match '^[/\\]' -or $n -match '^[A-Za-z]:' -or $n.Contains('\')) { [void]$bad.Add("$n (caminho invalido)"); continue }
                if (-not $expected.ContainsKey($k)) { [void]$bad.Add("$n (nao veio do publish)"); continue }
                $seen[$k] = $true
                if ($k -match '\.(json|config)$') {
                    $atRoot = -not $k.Contains('/')
                    $ok = $atRoot -and ($k -like '*.deps.json' -or $k -like '*.runtimeconfig.json' -or $k -eq $rootConfig.ToLowerInvariant())
                    if (-not $ok) { [void]$bad.Add("$n (json/config fora da lista permitida)") }
                }
            }
        } finally { $zip.Dispose() }
        foreach ($k in $expected.Keys) { if (-not $seen.ContainsKey($k)) { [void]$bad.Add("$k (no publish mas fora do zip)") } }
        if ($bad.Count -gt 0) {
            # Zip reprovado nao pode ficar em publish\ (o dispatcher sobe o que achar la)
            Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
            Fail ("allowlist do pacote $(Split-Path -Leaf $zipPath) falhou (zip apagado): " + ($bad -join ', '))
        }
        Write-Host ("allowlist OK: {0} ({1} arquivos)" -f (Split-Path -Leaf $zipPath), $seen.Count)
    }

    $ipbanZip = Join-Path $pub 'ipban-svc.zip'
    $compZip  = Join-Path $pub 'companionagent-svc.zip'
    New-FlatZip $ipbanDir $ipbanZip
    New-FlatZip $compDir $compZip
    Test-ZipAllowlist $ipbanZip $ipbanDir 'ipban.config'
    Test-ZipAllowlist $compZip $compDir 'appsettings.json'

    foreach ($z in @($ipbanZip, $compZip)) {
        $h = (Get-FileHash -Algorithm SHA256 -Path $z).Hash.ToLower()
        $size = (Get-Item $z).Length
        Write-Host ("{0}  size={1}  sha256={2}" -f (Split-Path -Leaf $z), $size, $h)
    }
    Write-Host 'OK'
    Set-Location -LiteralPath $script:startDir
    exit 0
} catch {
    Fail $_.Exception.Message
}
