# Imports a TCGPlayer Pricing Custom Export CSV into fact_price.
# Resolution strategy: each row -> (set_id, number) lookup against dim_card,
# then insert into fact_price with source_id='tcgplayer'. Unresolved rows
# accumulate into card_alias as quarantine entries for later manual review.
#
# Usage: .\import_tcgplayer_prices.ps1 -CsvPath "...\file.csv"
# Filename should encode the capture date as YYYYMMDD_HHMMSS.
param(
    [Parameter(Mandatory=$true)][string]$CsvPath
)

. "$PSScriptRoot\common.ps1"

# ---------- Capture date from filename ----------
# Filenames look like: TCGplayer__Pricing_Custom_Export_20230904_120008.csv
$captureAt = $null
if ((Split-Path -Leaf $CsvPath) -match '_(\d{8})_(\d{6})\.csv$') {
    $d = $matches[1]; $t = $matches[2]
    $captureAt = ('{0}-{1}-{2} {3}:{4}:{5}' -f $d.Substring(0,4), $d.Substring(4,2), $d.Substring(6,2), $t.Substring(0,2), $t.Substring(2,2), $t.Substring(4,2))
}
if (-not $captureAt) { throw 'Could not extract capture datetime from filename.' }
Write-Host "Capture timestamp: $captureAt"

# ---------- Schema check ----------
# The import deletes the old snapshot before loading the new one, so stop here if the
# database predates the shadowless variants.
$variantCount = & $script:DuckDb -csv $script:DbPath "SELECT COUNT(*) AS n FROM dim_variant WHERE variant_key IN ('shadowless','shadowlessHolofoil');" | Select-Object -Last 1
if ("$variantCount".Trim() -ne '2') { throw 'dim_variant has no shadowless variants. Run scripts/schema.sql against the database first (see README).' }

# ---------- Set-name resolver ----------
# Strip TCGPlayer's prefixes ("SWSH08: ", "SV01: ", "SM - ") and accept either match.
# We build a (normalized_name -> set_id) lookup from dim_set.
$setLookup = @{}
$rows = & $script:DuckDb -csv $script:DbPath "SELECT set_id, name FROM dim_set;"
foreach ($line in ($rows -split "`n" | Select-Object -Skip 1)) {
    if (-not $line.Trim()) { continue }
    $parts = $line -split ',', 2
    if ($parts.Length -lt 2) { continue }
    $sid = $parts[0].Trim('"')
    $name = $parts[1].Trim('"')
    $normalized = ($name -replace '[^a-zA-Z0-9]', '').ToLower()
    $setLookup[$normalized] = $sid
    # Also alias common shortened forms
    $shortName = ($name -replace '\s*&\s*', 'and') -replace '[^a-zA-Z0-9]', ''
    $setLookup[$shortName.ToLower()] = $sid
}
Write-Host ('  set name lookup: {0} entries' -f $setLookup.Count)

# Manual aliases for TCGPlayer set names that don't normalize cleanly to a single dim_set entry.
# Built from `card_alias` quarantine analysis. Empty string = recognized but no dim_set mapping
# (e.g., WCD reprints aren't in pokemontcg.io's catalog).
$tcgSetAliases = @{
    # ---- Unmappable buckets (recognized but no canonical set in dim_set) ----
    'World Championship Decks'         = ''     # multi-set bundle, original cards live in their own sets
    'Deck Exclusives'                  = ''     # theme-deck non-holos, need Product Name parsing
    'Miscellaneous Cards & Products'   = ''     # catch-all
    'Prize Pack Series Cards'          = ''     # reprints, need Product Name parsing
    'Alternate Art Promos'             = ''     # varied origins
    'Jumbo Cards'                      = ''     # oversized, no standard equivalent
    'League & Championship Cards'      = ''     # varied origins, mostly stamps
    'Blister Exclusives'               = ''     # varied origins
    'Trading Card Game Classic'        = ''     # 2023 boxed product, not in pokemontcg.io
    'Player Placement Trainer Promos'  = ''     # collector-show distribution
    'Kids WB Promos'                   = ''     # tiny set, not catalogued

    # ---- Trainer Kits not in dim_set (left empty until/unless seeded) ----
    'XY Trainer Kit: Bisharp & Wigglytuff'      = ''
    'XY Trainer Kit: Sylveon & Noivern'         = ''
    'XY Trainer Kit: Pikachu Libre & Suicune'   = ''
    'XY Trainer Kit: Latias & Latios'           = ''
    'SM Trainer Kit: Lycanroc & Alolan Raichu'  = ''
    'SM Trainer Kit: Alolan Sandslash & Alolan Ninetales' = ''
    'BW Trainer Kit: Excadrill & Zoroark'       = ''
    'HGSS Trainer Kit: Gyarados & Raichu'       = ''

    # ---- Battle Academy products (not in pokemontcg.io) ----
    'Battle Academy'                   = ''
    'Battle Academy 2022'              = ''
    'Battle Academy 2024'              = ''

    # ---- WOTC ----
    'Base Set'                         = 'base1'
    'Base Set (Shadowless)'            = 'base1'   # same cards as Base Set; the SQL below moves them to shadowless variants
    'WoTC Promo'                       = 'basep'

    # ---- EX/DP/HGSS era promos ----
    'Nintendo Promos'                  = 'np'
    'Diamond and Pearl Promos'         = 'dpp'
    'HGSS Promos'                      = 'hsp'

    # ---- BW era ----
    'Black and White Promos'           = 'bwp'
    'Black and White'                  = 'bw1'
    'Plasma Storm'                     = 'bw8'    # was wrong: bw9 is Plasma Freeze
    'Plasma Freeze'                    = 'bw9'
    'Plasma Blast'                     = 'bw10'
    'Boundaries Crossed'               = 'bw7'
    'Next Destinies'                   = 'bw4'    # was wrong: bw5 is Dark Explorers
    'Dark Explorers'                   = 'bw5'
    'Emerging Powers'                  = 'bw2'
    'Dragons Exalted'                  = 'bw6'
    'Legendary Treasures'              = 'bw11'
    'Dragon Vault'                     = 'dv1'
    'Noble Victories'                  = 'bw3'

    # ---- XY era ----
    'XY Promos'                        = 'xyp'
    'XY Base Set'                      = 'xy1'
    'Kalos Starter Set'                = 'xy0'

    # ---- SM era ----
    'SM Base Set'                      = 'sm1'
    'SM Promos'                        = 'smp'
    'Shining Legends'                  = 'sm35'
    'Dragon Majesty'                   = 'sm75'
    'Detective Pikachu'                = 'det1'
    'Hidden Fates'                     = 'sm115'
    'Hidden Fates Shiny Vault'         = 'sma'

    # ---- SwSh era ----
    'SWSH01: Sword & Shield Base Set'  = 'swsh1'
    'SWSH10: Astral Radiance'          = 'swsh10'
    'SWSH: Sword & Shield Promo Cards' = 'swshp'
    'SWSH: Crown Zenith'               = 'swsh12pt5'
    'SWSH: Crown Zenith: Galarian Gallery' = 'swsh12pt5gg'
    'Pokemon GO'                       = 'pgo'
    'Shining Fates'                    = 'swsh45'
    'Shining Fates Shiny Vault'        = 'swsh45sv'
    'Celebrations'                     = 'cel25'
    'Celebrations: Classic Collection' = 'cel25c'

    # ---- SV era (the big recovery bucket) ----
    'SV01: Scarlet & Violet Base Set'  = 'sv1'
    'SV02: Paldea Evolved'             = 'sv2'
    'SV03: Obsidian Flames'            = 'sv3'
    'SV: Scarlet & Violet 151'         = 'sv3pt5'
    'SV: Paradox Rift'                 = 'sv4'
    'SV: Paldean Fates'                = 'sv4pt5'
    'SV: Temporal Forces'              = 'sv5'
    'SV: Twilight Masquerade'          = 'sv6'
    'SV: Shrouded Fable'               = 'sv6pt5'
    'SV: Stellar Crown'                = 'sv7'
    'SV: Surging Sparks'               = 'sv8'
    'SV: Prismatic Evolutions'         = 'sv8pt5'
    'SV09: Journey Together'           = 'sv9'
    'SV: Journey Together'             = 'sv9'
    'SV10: Destined Rivals'            = 'sv10'
    'SV: Destined Rivals'              = 'sv10'
    'SV: White Flare'                  = 'rsv10pt5'
    'SV: Black Bolt'                   = 'zsv10pt5'
    'SV: Scarlet & Violet Promo Cards' = 'svp'

    # ---- Mega Evolution era (newest) ----
    'ME01: Mega Evolution'             = 'me1'
    'ME: Mega Evolution'               = 'me1'
    'ME02: Phantasmal Flames'          = 'me2'
    'ME: Phantasmal Flames'            = 'me2'
    'ME: Ascended Heroes'              = 'me2pt5'
    'ME03: Perfect Order'              = 'me3'
    'ME: Perfect Order'                = 'me3'
    'ME: Chaos Rising'                 = 'me4'
    'ME: Mega Evolution Promo'         = ''      # MEP set not in dim_set yet

    # ---- Older direct mappings (carried forward from earlier work) ----
    'Expedition'                       = 'ecard1'
    'Triumphant'                       = 'hgss4'
    'Unleashed'                        = 'hgss2'
    'Undaunted'                        = 'hgss3'
    'HeartGold SoulSilver'             = 'hgss1'
    'Call of Legends'                  = 'col1'
    'McDonald''s Collection 2022'      = 'mcd22'
}

function Resolve-SetId {
    param([string]$TcgSetName)
    if (-not $TcgSetName) { return $null }
    # Hard alias first (covers special cases that don't normalize cleanly)
    if ($tcgSetAliases.ContainsKey($TcgSetName)) { return $tcgSetAliases[$TcgSetName] }
    # Strip code prefix like "SWSH08: ", "SV01: ", "SM - ", "XY - "
    $stripped = $TcgSetName `
        -replace '^[A-Z]+\d+:\s*', '' `
        -replace '^[A-Z]+\s*-\s*', '' `
        -replace '^Sw_Shield\s*-\s*', '' `
        -replace '^Sw_Sh\s*-\s*', ''
    # Strip trailing "Base Set" (the "SV01: ... Base Set" form usually means the base/main set of that series)
    $stripped = $stripped -replace '\s+Base\s+Set\s*$',''
    $norm = ($stripped -replace '[^a-zA-Z0-9]', '').ToLower()
    if ($setLookup.ContainsKey($norm)) { return $setLookup[$norm] }
    # Try the original name too (some are already clean)
    $norm2 = ($TcgSetName -replace '[^a-zA-Z0-9]', '').ToLower()
    if ($setLookup.ContainsKey($norm2)) { return $setLookup[$norm2] }
    return $null
}

# ---------- Condition + variant mapping ----------
$conditionMap = @{
    'Near Mint'         = 'NM'
    'Lightly Played'    = 'LP'
    'Moderately Played' = 'MP'
    'Heavily Played'    = 'HP'
    'Damaged'           = 'DMG'
}

# TCGPlayer condition strings can carry a variant suffix, e.g.
#   "Lightly Played Reverse Holofoil", "Near Mint 1st Edition Holofoil".
# Longest-match-first so '1st Edition Holofoil' beats '1st Edition'.
$conditionVariantSuffixes = @(
    @{ suffix='1st Edition Holofoil'; variant='1stEditionHolofoil' }
    @{ suffix='Unlimited Holofoil';   variant='unlimitedHolofoil' }
    @{ suffix='Reverse Holofoil';     variant='reverseHolofoil' }
    @{ suffix='1st Edition';          variant='1stEdition' }
    @{ suffix='Unlimited';            variant='unlimited' }
    @{ suffix='Holofoil';             variant='holofoil' }
)

function Split-ConditionAndVariant {
    # Returns @{ condId; variant } or $null if condition is unparseable / sealed.
    param([string]$ConditionRaw)
    if (-not $ConditionRaw) { return $null }
    if ($ConditionRaw -eq 'Unopened') { return $null }   # Sealed product — out of scope for fact_price.
    foreach ($s in $conditionVariantSuffixes) {
        if ($ConditionRaw -match ("\s+" + [regex]::Escape($s.suffix) + "\s*$")) {
            $baseCond = ($ConditionRaw -replace ("\s+" + [regex]::Escape($s.suffix) + "\s*$"), '').Trim()
            if ($conditionMap.ContainsKey($baseCond)) {
                return @{ condId = $conditionMap[$baseCond]; variant = $s.variant }
            }
            return $null
        }
    }
    # No variant suffix — Condition is just the grade.
    if ($conditionMap.ContainsKey($ConditionRaw.Trim())) {
        return @{ condId = $conditionMap[$ConditionRaw.Trim()]; variant = $null }
    }
    return $null
}

function Get-VariantFromProductName {
    param([string]$ProductName, [string]$Number)
    # The Product Name occasionally encodes the printing in parentheses at the end:
    #   "Foo (Holo)", "Foo (Non-Holo)", "Foo (Reverse Holo)", "Foo (Cosmos Holo)",
    #   "Foo (1st Edition)", "Foo (#15 - Non-Holo)" etc.
    # Default to 'normal' when no marker is present.
    if (-not $ProductName) { return 'normal' }
    if ($ProductName -match '(?i)\(.*Reverse\s+Holo.*\)')       { return 'reverseHolofoil' }
    if ($ProductName -match '(?i)\(.*Cosmos\s+Holo.*\)')        { return 'cosmosHolofoil' }
    if ($ProductName -match '(?i)\(.*Non[\-\s]?Holo.*\)')       { return 'nonHoloDeck' }
    if ($ProductName -match '(?i)\(.*1st\s+Edition\s+Holo.*\)') { return '1stEditionHolofoil' }
    if ($ProductName -match '(?i)\(.*1st\s+Edition.*\)')        { return '1stEdition' }
    if ($ProductName -match '(?i)\(.*Unlimited\s+Holo.*\)')     { return 'unlimitedHolofoil' }
    if ($ProductName -match '(?i)\(.*Unlimited.*\)')            { return 'unlimited' }
    if ($ProductName -match '(?i)\(.*Holo.*\)')                 { return 'holofoil' }
    if ($ProductName -match '(?i)\(.*Stamp.*\)')                { return 'stampedPromo' }
    return 'normal'
}

function Normalize-Number {
    param([string]$Number)
    # Examples in the CSV: "067/147", "182b/214", "098a/122", "SM166"
    # Goal: produce a key that matches dim_card.number, which strips the "/total" and zero padding.
    if (-not $Number) { return $null }
    $n = $Number.Trim()
    if ($n -match '^(.+?)/') { $n = $matches[1] }
    # Strip leading zeros from the numeric portion only (keep any letter suffix like 'a', 'b')
    if ($n -match '^(\d+)([A-Za-z]?)$') {
        $num = [int]$matches[1]; $suffix = $matches[2]
        return "$num$suffix"
    }
    return $n
}

# ---------- Pass 1: extract distinct (set_name, number) keys and resolve them in DuckDB in one shot ----------
# Reading 14k rows row-by-row through CLI calls would be glacial. Instead, build a staging CSV
# containing { row_id, set_name_raw, set_id_guessed, number_raw, number_norm, product_name,
#              condition, market, low, low_with_ship, direct_low, total_qty }, COPY it into a
# temp table, then do all the joins in SQL.

$stagingCsv = Join-Path $script:RawDir '_stage_tcgplayer.csv'
$rows = New-Object System.Collections.ArrayList
[void]$rows.Add('row_id,set_name_raw,set_id_guessed,number_raw,number_norm,product_name,variant_key,condition_id_guessed,condition_raw,market,low,low_with_ship,direct_low,total_qty')

Write-Host 'Reading and pre-resolving rows...'
$csvRows = Import-Csv -Path $CsvPath
$rowId = 0; $skippedNonPokemon = 0; $skippedSealed = 0
foreach ($r in $csvRows) {
    $rowId++
    if ($r.'Product Line' -ne 'Pokemon') { $skippedNonPokemon++; continue }

    # Condition column is authoritative: it encodes both grade and variant (e.g.,
    # "Lightly Played Reverse Holofoil"). Falls back to Product Name parsing when the
    # condition has no variant suffix (older catalogs, sealed/Promo rows).
    $cv = Split-ConditionAndVariant -ConditionRaw $r.Condition
    if (-not $cv) { $skippedSealed++; continue }
    $condId = $cv.condId
    $variant = if ($cv.variant) { $cv.variant } else { Get-VariantFromProductName -ProductName $r.'Product Name' -Number $r.Number }

    $setId = Resolve-SetId -TcgSetName $r.'Set Name'
    $numNorm = Normalize-Number -Number $r.Number

    # tcgplayer_id is just the source row's TCGplayer Id, used as the external_id for card_alias
    $row = @(
        ConvertTo-CsvField $r.'TCGplayer Id'
        ConvertTo-CsvField $r.'Set Name'
        ConvertTo-CsvField $setId
        ConvertTo-CsvField $r.Number
        ConvertTo-CsvField $numNorm
        ConvertTo-CsvField $r.'Product Name'
        ConvertTo-CsvField $variant
        ConvertTo-CsvField $condId
        ConvertTo-CsvField $r.Condition
        ConvertTo-CsvField $r.'TCG Market Price'
        ConvertTo-CsvField $r.'TCG Low Price'
        ConvertTo-CsvField $r.'TCG Low Price With Shipping'
        ConvertTo-CsvField $r.'TCG Direct Low'
        ConvertTo-CsvField $r.'Total Quantity'
    ) -join ','
    [void]$rows.Add($row)
}

Write-Utf8 -Path $stagingCsv -Content ($rows -join "`n")
Write-Host ('  staged {0} Pokemon rows ({1} non-Pokemon skipped)' -f ($rows.Count - 1), $skippedNonPokemon)

# ---------- Pass 2: load into a temp DuckDB table, resolve to card_id, write fact_price + quarantine ----------
# Clear prior runs of THIS snapshot so re-imports are idempotent
$cleanup = @"
DELETE FROM fact_price   WHERE captured_at = TIMESTAMP '$captureAt' AND source_id = 'tcgplayer';
DELETE FROM card_alias   WHERE source_id = 'tcgplayer' AND card_id IS NULL;
"@
Invoke-Duck -Sql $cleanup

$sql = @"
DROP TABLE IF EXISTS stage_tcg;
-- all_varchar: type sniffing turns an all-numeric number column into BIGINT, and the join
-- below then fails on dim_card numbers such as 'SM166'. DISTINCT drops repeated file lines.
CREATE TABLE stage_tcg AS
SELECT ROW_NUMBER() OVER () AS stage_id, *
FROM (SELECT DISTINCT * FROM read_csv_auto('$($stagingCsv -replace '\\','/')', header=true, all_varchar=true));

-- Resolve to card_id via (set_id, number_norm). A few sets reuse a number for different
-- cards (Celebrations Classic Collection has four cards numbered 15). There the product
-- name must pick exactly one card; otherwise the row is quarantined, not guessed.
--
-- Base Set (Shadowless) shares set_id 'base1' with Base Set, so the printing has to live in
-- the variant. 1st Edition rows keep their variant: every 1st Edition Base card is shadowless.
DROP TABLE IF EXISTS resolved_tcg;
CREATE TABLE resolved_tcg AS
WITH candidate AS (
  SELECT
    s.stage_id,
    c.card_id,
    starts_with(regexp_replace(lower(s.product_name), '[^a-z0-9]', '', 'g'),
                regexp_replace(lower(c.name),         '[^a-z0-9]', '', 'g')) AS name_matches
  FROM stage_tcg s
  JOIN dim_card c
    ON c.set_id = s.set_id_guessed
    AND c.number = s.number_norm
),
picked AS (
  SELECT
    stage_id,
    CASE WHEN COUNT(*) = 1                             THEN MAX(card_id)
         WHEN COUNT(*) FILTER (WHERE name_matches) = 1 THEN MAX(card_id) FILTER (WHERE name_matches)
    END AS card_id
  FROM candidate
  GROUP BY stage_id
)
SELECT
  s.* REPLACE (
    CASE WHEN lower(s.set_name_raw) = 'base set (shadowless)' THEN
      CASE s.variant_key
        WHEN 'normal'            THEN 'shadowless'
        WHEN 'unlimited'         THEN 'shadowless'
        WHEN 'holofoil'          THEN 'shadowlessHolofoil'
        WHEN 'unlimitedHolofoil' THEN 'shadowlessHolofoil'
        ELSE s.variant_key END
    ELSE s.variant_key END AS variant_key
  ),
  p.card_id
FROM stage_tcg s
LEFT JOIN picked p USING (stage_id);

SELECT
  COUNT(*) AS total_rows,
  COUNT(card_id) AS matched,
  COUNT(*) - COUNT(card_id) AS unmatched,
  SUM(CASE WHEN set_id_guessed IS NULL OR set_id_guessed = '' THEN 1 ELSE 0 END) AS unmatched_set,
  SUM(CASE WHEN condition_id_guessed IS NULL OR condition_id_guessed = '' THEN 1 ELSE 0 END) AS unmatched_condition
FROM resolved_tcg;

-- Several TCGPlayer products can still land on one (card, variant, condition) key.
-- Quantities are summed. The price comes whole from one row, never blended:
--   has a market price > lowest market price > lowest low price > lowest TCGplayer Id.
-- Lowest, because the extra products are usually special versions of the plain card.
DROP TABLE IF EXISTS keyed_tcg;
CREATE TABLE keyed_tcg AS
WITH typed AS (
  SELECT
    card_id,
    variant_key,
    condition_id_guessed                     AS condition_id,
    row_id,
    set_name_raw,
    product_name,
    TRY_CAST(low AS DECIMAL(10,2))           AS price_low,
    TRY_CAST(market AS DECIMAL(10,2))        AS price_market,
    TRY_CAST(low_with_ship AS DECIMAL(10,2)) AS price_high,
    TRY_CAST(total_qty AS INTEGER)           AS qty
  FROM resolved_tcg
  WHERE card_id IS NOT NULL
    AND condition_id_guessed <> ''
)
SELECT
  *,
  COUNT(*) OVER (PARTITION BY card_id, variant_key, condition_id) AS rows_in_key,
  SUM(qty) OVER (PARTITION BY card_id, variant_key, condition_id) AS key_qty,
  ROW_NUMBER() OVER (
    PARTITION BY card_id, variant_key, condition_id
    ORDER BY CASE WHEN price_market > 0 THEN 0 ELSE 1 END,
             price_market NULLS LAST,
             price_low NULLS LAST,
             TRY_CAST(row_id AS BIGINT) NULLS LAST,
             row_id, set_name_raw, product_name
  ) AS price_rank
FROM typed;

-- Insert one row per key into fact_price. No ON CONFLICT: the cleanup step already removed
-- this snapshot, so a conflict here is a bug and should fail loudly.
INSERT INTO fact_price (captured_at, card_id, variant_key, condition_id, source_id, price_low, price_market, price_mid, price_high, listing_count)
SELECT
  TIMESTAMP '$captureAt' AS captured_at,
  card_id,
  variant_key,
  condition_id,
  'tcgplayer'            AS source_id,
  price_low,
  price_market,
  NULL                   AS price_mid,
  price_high,
  key_qty                AS listing_count
FROM keyed_tcg
WHERE price_rank = 1;

-- Re-import repair: earlier versions of this script filed Shadowless copies under the
-- Base Set variants, and copied shared-number rows onto every card with that number.
-- Remove rows this same file would have written that way and no longer does. Everything
-- else on this date stays, including rows that came from a later export the same day.
DELETE FROM fact_inventory_snapshot AS i
WHERE i.snapshot_date = DATE_TRUNC('day', TIMESTAMP '$captureAt')::DATE
  AND EXISTS (
    SELECT 1
    FROM stage_tcg s
    JOIN dim_card c ON c.set_id = s.set_id_guessed AND c.number = s.number_norm
    WHERE c.card_id = i.card_id
      AND s.variant_key = i.variant_key
      AND s.condition_id_guessed = i.condition_id
      AND TRY_CAST(s.total_qty AS INTEGER) = i.qty
  )
  AND NOT EXISTS (
    SELECT 1
    FROM keyed_tcg k
    WHERE k.card_id = i.card_id
      AND k.variant_key = i.variant_key
      AND k.condition_id = i.condition_id
      AND k.key_qty > 0
  )
  AND NOT EXISTS (
    SELECT 1
    FROM fact_price later
    WHERE later.source_id = 'tcgplayer'
      AND later.card_id = i.card_id
      AND later.variant_key = i.variant_key
      AND later.condition_id = i.condition_id
      AND later.captured_at::DATE = i.snapshot_date
      AND later.captured_at > TIMESTAMP '$captureAt'
      AND later.listing_count = i.qty
  );

-- Inventory keeps one row per day, so with several exports in a day the latest one that
-- lists a key decides its quantity, whatever order the files are imported in.
-- fact_price.listing_count holds the quantity each export reported.
--
-- This file reports zero copies: remove the row if an earlier export that day wrote it.
DELETE FROM fact_inventory_snapshot AS i
WHERE i.snapshot_date = DATE_TRUNC('day', TIMESTAMP '$captureAt')::DATE
  AND EXISTS (
    SELECT 1
    FROM keyed_tcg k
    WHERE k.card_id = i.card_id
      AND k.variant_key = i.variant_key
      AND k.condition_id = i.condition_id
      AND k.key_qty = 0
  )
  AND EXISTS (
    SELECT 1
    FROM fact_price earlier
    WHERE earlier.source_id = 'tcgplayer'
      AND earlier.card_id = i.card_id
      AND earlier.variant_key = i.variant_key
      AND earlier.condition_id = i.condition_id
      AND earlier.captured_at::DATE = i.snapshot_date
      AND earlier.captured_at < TIMESTAMP '$captureAt'
      AND earlier.listing_count = i.qty
  );

-- Dual-write: rows with Total Quantity > 0 are the seller's actual inventory.
-- Upsert into fact_inventory_snapshot keyed by snapshot_date (no time-of-day).
-- key_qty is already the total for the key, so re-importing the file does not add to it.
-- Keys that a later export the same day also lists are left to that export.
INSERT INTO fact_inventory_snapshot (snapshot_date, card_id, variant_key, condition_id, qty)
SELECT
  DATE_TRUNC('day', TIMESTAMP '$captureAt')::DATE AS snapshot_date,
  card_id,
  variant_key,
  condition_id,
  key_qty AS qty
FROM keyed_tcg k
WHERE price_rank = 1
  AND key_qty > 0
  AND NOT EXISTS (
    SELECT 1
    FROM fact_price later
    WHERE later.source_id = 'tcgplayer'
      AND later.card_id = k.card_id
      AND later.variant_key = k.variant_key
      AND later.condition_id = k.condition_id
      AND later.captured_at::DATE = TIMESTAMP '$captureAt'::DATE
      AND later.captured_at > TIMESTAMP '$captureAt'
      AND later.listing_count IS NOT NULL
  )
ON CONFLICT (snapshot_date, card_id, variant_key, condition_id) DO UPDATE SET qty = excluded.qty;

-- Quarantine unmatched rows into card_alias so we can review patterns
INSERT INTO card_alias (source_id, external_id, card_id, variant_key, confidence, notes)
SELECT
  'tcgplayer' AS source_id,
  row_id      AS external_id,
  NULL        AS card_id,
  variant_key,
  'auto-quarantined' AS confidence,
  'set=' || COALESCE(set_name_raw,'')
  || ' | guessed_set=' || COALESCE(set_id_guessed,'NULL')
  || ' | num=' || COALESCE(number_raw,'')
  || ' | product=' || COALESCE(product_name,'') AS notes
FROM resolved_tcg
WHERE card_id IS NULL
ON CONFLICT (source_id, external_id) DO NOTHING;

-- Stats
SELECT 'fact_price total rows' AS metric, COUNT(*) AS n FROM fact_price
UNION ALL SELECT 'distinct cards with prices', COUNT(DISTINCT card_id) FROM fact_price
UNION ALL SELECT 'card_alias quarantine rows', COUNT(*) FROM card_alias WHERE card_id IS NULL
UNION ALL SELECT 'keys shared by several products', COUNT(*) FROM keyed_tcg WHERE rows_in_key > 1 AND price_rank = 1;

-- Every row behind a shared key. The full list stays in keyed_tcg until the next import.
SELECT card_id, variant_key, condition_id, row_id AS tcgplayer_id, set_name_raw, product_name,
       price_market, qty, price_rank = 1 AS price_used
FROM keyed_tcg
WHERE rows_in_key > 1
ORDER BY card_id, variant_key, condition_id, price_rank;
"@
Write-Host 'Loading staging table and resolving...'
Invoke-Duck -Sql $sql
