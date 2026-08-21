# Shared paths and helpers for pokemon_data pipeline scripts.
# Source: . .\common.ps1

# Fail loudly. Without this, a failed cmdlet mid-script is a warning at most and
# every downstream step runs on stale or absent data.
$ErrorActionPreference = 'Stop'

# ---------- Paths ----------
# Resolution order: $env:PTCG_DATA_ROOT, else the repo root. This file lives in
# <root>/scripts, so '..' is the root and the checkout is self-contained.
if ($env:PTCG_DATA_ROOT) {
    $script:DataRoot = $env:PTCG_DATA_ROOT
} else {
    $script:DataRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}
$script:RawDir = Join-Path $script:DataRoot 'raw'
$script:DbPath = Join-Path $script:DataRoot 'pipeline.duckdb'

if (-not (Test-Path $script:RawDir)) {
    New-Item -ItemType Directory -Path $script:RawDir -Force | Out-Null
}

# ---------- DuckDB binary ----------
# Prefer an explicit override, then whatever is on PATH, then the pinned winget
# location as a last resort.
$script:DuckDb = $env:PTCG_DUCKDB
if (-not $script:DuckDb) {
    $found = Get-Command duckdb -ErrorAction SilentlyContinue
    if ($found) { $script:DuckDb = $found.Source }
}
if (-not $script:DuckDb) {
    $script:DuckDb = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\DuckDB.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\duckdb.exe'
}
if (-not (Test-Path $script:DuckDb)) {
    throw "DuckDB CLI not found. Put 'duckdb' on PATH or set `$env:PTCG_DUCKDB. Last path tried: $script:DuckDb"
}

function Invoke-Duck {
    param([string]$Sql, [string]$ReadFile)
    if ($ReadFile) {
        & $script:DuckDb $script:DbPath ".read '$($ReadFile -replace '\\','/')'"
        if ($LASTEXITCODE -ne 0) {
            throw "DuckDB exited $LASTEXITCODE running file: $ReadFile"
        }
    } else {
        # Write the SQL to a temp file and read it back - passing multi-line SQL
        # directly as a command-line argument breaks because PowerShell mangles
        # newlines and DuckDB tries to parse pieces of the SQL as CLI flags.
        $tmp = New-TemporaryFile
        try {
            [System.IO.File]::WriteAllText($tmp.FullName, $Sql, [System.Text.UTF8Encoding]::new($false))
            & $script:DuckDb $script:DbPath ".read '$($tmp.FullName -replace '\\','/')'"
            if ($LASTEXITCODE -ne 0) {
                $preview = ($Sql -split "`n" | Select-Object -First 12) -join "`n"
                throw "DuckDB exited $LASTEXITCODE. Note that .read stops at the first failing statement, so earlier statements in this batch have already been applied. SQL begins:`n$preview"
            }
        } finally { Remove-Item $tmp.FullName -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-DuckScalar {
    # Single value out of DuckDB, for assertions and progress reporting.
    param([string]$Sql)
    $out = & $script:DuckDb $script:DbPath -noheader -list $Sql
    if ($LASTEXITCODE -ne 0) { throw "DuckDB exited $LASTEXITCODE running: $Sql" }
    return ($out | Where-Object { $_.Trim() } | Select-Object -First 1)
}

function Invoke-CachedFetch {
    # Fetch $Uri into $OutFile with exponential-backoff retries, validating the
    # payload before it is allowed to become the cache entry.
    #
    # Invoke-WebRequest -OutFile writes whatever body it receives, so a rate-limit
    # notice or an HTML error page gets cached as data and is parsed as JSON on the
    # next run. Downloading to a .partial file and only promoting it after it parses
    # means a bad response can never masquerade as a good cache hit.
    param(
        [Parameter(Mandatory=$true)][string]$Uri,
        [Parameter(Mandatory=$true)][string]$OutFile,
        [int]$MaxAttempts = 5,
        [string]$Method = 'GET',
        [string]$Body,
        [string]$ContentType = 'application/json',
        [scriptblock]$Validate
    )
    $tmp = "$OutFile.partial"
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            if (Test-Path $tmp) { Remove-Item $tmp -Force }
            $params = @{
                Uri             = $Uri
                UseBasicParsing = $true
                OutFile         = $tmp
                TimeoutSec      = 60
                Method          = $Method
            }
            if ($Body) {
                $params['Body']        = $Body
                $params['ContentType'] = $ContentType
            }
            Invoke-WebRequest @params

            $parsed = Read-Utf8Json -Path $tmp
            if ($null -eq $parsed) { throw "Response did not parse as JSON." }
            if ($Validate) {
                if (-not (& $Validate $parsed)) { throw "Response parsed but carried no usable payload." }
            }

            Move-Item -Path $tmp -Destination $OutFile -Force
            Start-Sleep -Milliseconds 200
            return $parsed
        } catch {
            if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
            if ($attempt -ge $MaxAttempts) {
                throw "Failed to fetch $Uri after $MaxAttempts attempts: $($_.Exception.Message)"
            }
            $wait = [int][math]::Pow(2, $attempt)
            Write-Host ('  attempt {0} failed: {1}. Retrying in {2}s...' -f $attempt, $_.Exception.Message, $wait)
            Start-Sleep -Seconds $wait
        }
    }
}

function Read-Utf8Json {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function ConvertTo-CsvField {
    # Escape a value for CSV. Wraps in quotes if needed; doubles internal quotes.
    param($Value)
    if ($null -eq $Value) { return '' }
    $s = [string]$Value
    if ($s -match '[",\r\n]') {
        return '"' + ($s -replace '"','""') + '"'
    }
    return $s
}
