# Seeds dim_set from pokemontcg.io. Caches raw JSON to raw/sets.json.
# Idempotent: re-running upserts dim_set (insert new sets, refresh existing).

. "$PSScriptRoot\common.ps1"

$rawFile = Join-Path $script:RawDir 'sets.json'

Write-Host 'Fetching all sets from pokemontcg.io...'
$data = Invoke-CachedFetch -Uri 'https://api.pokemontcg.io/v2/sets?pageSize=500' -OutFile $rawFile `
    -Validate { param($j) $j.data -and $j.data.Count -gt 0 }
Write-Host "  Fetched $($data.data.Count) sets."

# Write CSV
$csvPath = Join-Path $script:RawDir '_seed_sets.csv'
$lines = New-Object System.Collections.ArrayList
[void]$lines.Add('set_id,name,series,printed_total,total,release_date,ptcgo_code,symbol_url,logo_url,updated_at')

foreach ($s in $data.data) {
    # Normalize dates. The source occasionally emits malformed strings (e.g. "2026/003/26"),
    # so we validate against a strict pattern and null-out anything that doesn't match.
    $relDate = ''
    if ($s.releaseDate) {
        $candidate = $s.releaseDate -replace '/','-'
        if ($candidate -match '^\d{4}-\d{2}-\d{2}$') { $relDate = $candidate }
    }
    $updated = ''
    if ($s.updatedAt) {
        $candidate = ($s.updatedAt -replace '/','-') -replace ' ', 'T'
        if ($candidate -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$') { $updated = $candidate }
    }
    $row = @(
        ConvertTo-CsvField $s.id
        ConvertTo-CsvField $s.name
        ConvertTo-CsvField $s.series
        ConvertTo-CsvField $s.printedTotal
        ConvertTo-CsvField $s.total
        ConvertTo-CsvField $relDate
        ConvertTo-CsvField $s.ptcgoCode
        ConvertTo-CsvField $s.images.symbol
        ConvertTo-CsvField $s.images.logo
        ConvertTo-CsvField $updated
    ) -join ','
    [void]$lines.Add($row)
}

Write-Utf8 -Path $csvPath -Content ($lines -join "`n")
Write-Host "  Wrote CSV: $csvPath"

# Load into DuckDB
# Staged upsert rather than delete-and-reload: dim_card.set_id is a declared FK to
# dim_set, so DELETE FROM dim_set raises a constraint error the moment any card
# exists. The old delete-and-reload could only ever succeed on an empty database,
# and because Invoke-Duck ignored the exit code it reported success either way --
# new sets silently stopped arriving after the first run.
$sql = @"
CREATE OR REPLACE TEMP TABLE _staging_set AS
SELECT * FROM read_csv_auto('$($csvPath -replace '\\','/')', header = true, nullstr = '');

-- Insert sets we have never seen
INSERT INTO dim_set
SELECT s.* FROM _staging_set s
LEFT JOIN dim_set d ON d.set_id = s.set_id
WHERE d.set_id IS NULL;

-- Refresh mutable fields on sets we already have
UPDATE dim_set AS d
SET name          = s.name,
    series        = s.series,
    printed_total = s.printed_total,
    total         = s.total,
    release_date  = s.release_date,
    ptcgo_code    = s.ptcgo_code,
    symbol_url    = s.symbol_url,
    logo_url      = s.logo_url,
    updated_at    = s.updated_at
FROM _staging_set s
WHERE d.set_id = s.set_id;

SELECT COUNT(*) AS set_count, MIN(release_date) AS earliest, MAX(release_date) AS latest FROM dim_set;
"@
Invoke-Duck -Sql $sql
