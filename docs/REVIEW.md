# Pipeline review — findings and remediation plan

Review of the pricing pipeline at commit `2b1549c`, 21 Aug 2026.

**24 findings.** 6 were reproduced against a live DuckDB 1.5.5 instance loaded from
this repo's own `scripts/schema.sql`; 7 more were verified by search or Unicode test;
the rest were read directly from source, or marked *judgment* where they are
calibration opinions rather than defects.

The reviewing session had no access to `pipeline.duckdb`, `raw/`, or `reports/` —
all are gitignored. Every finding therefore comes from committed source plus
behaviour reproduced on a schema rebuilt from `schema.sql`. Findings marked
*judgment* have not been checked against real data and should be re-tested against
the actual snapshots before acting on them.

| Layer | Crit | High | Med | Low | Total | Dominant failure mode |
|---|--:|--:|--:|--:|--:|---|
| Docs vs. code | 3 | 1 | 0 | 0 | 4 | Features described as built, absent in source |
| Ingestion | 2 | 4 | 2 | 1 | 9 | Silent failure; nothing checks whether it worked |
| Warehouse / analytics | 0 | 4 | 6 | 1 | 11 | Same concept implemented several ways |
| **All layers** | **5** | **9** | **8** | **2** | **24** | |

---

## Summary

`views.sql` contains real analytical work — the promo-cohort diagnosis and the
condition-compression meta signal are both good ideas, carefully reasoned and
honestly documented. That is the asset worth protecting.

Two themes dominate the findings:

1. **Three features the README presents as working do not exist in the code** — the
   curation layer, alias resolution, and the entire HTML/PDF output stage. For a repo
   framed as a case study this is the highest-severity issue: it is findable in ninety
   seconds and costs more credibility than any SQL bug.
2. **The analytics are structurally locked to exactly two snapshots**, first and last.
   Every "trend", "momentum" and "delta" is a single point-to-point difference across
   2.75 years. Historical trend tracking needs the views rewritten, not just more data.

---

## A. Docs vs. code

### D-01 · Critical · verified · The curation layer is inert
`scripts/schema.sql:136-159`

README claims a trust hierarchy (`card_override` > `outlier_flag` > raw fact) and that
"the views always read the cleaned, curated layer". All three tables are created in
`schema.sql` and referenced nowhere else in the repository — nothing writes them and
nothing reads them.

```
$ grep -rn "card_override\|outlier_flag\|card_note" --include=*.sql --include=*.ps1 . | grep -v schema.sql
(no output)
```

**Fix.** Add one `v_fact_price_curated` view that applies overrides and filters active
outlier flags, then point every `mv_` at it instead of `fact_price` — ~15 lines plus a
find-and-replace. Otherwise move the claim to the "planned" column.

### D-02 · Critical · verified · Quarantined aliases are written but never read
`scripts/import_tcgplayer_prices.ps1:330-381`

Design principle #4, "quarantine over guess", is half-built. Unmatched rows are parked
in `card_alias` with `card_id = NULL`, but the resolver joins `dim_card` on
`(set_id_guessed, number_norm)` only and never consults `card_alias`. Fill in a correct
`card_id` by hand and the next import ignores it and re-quarantines the row.

**Fix.** Add `LEFT JOIN card_alias a ON a.source_id='tcgplayer' AND a.external_id = s.row_id`
and coalesce: `COALESCE(a.card_id, c.card_id)`. Manual review then compounds, which is
the point of a quarantine bucket.

### D-03 · Critical · verified · The output layer does not exist
`scripts/build_dashboard.ps1:2` and `:126`

The README pipeline diagram ends `views → HTML/PDF (Chrome headless)`, the stack line
advertises "Chrome headless (HTML → PDF)", and both build scripts open by describing a
render step. Neither performs one. `build_dashboard.ps1` writes `dashboard_data.json`
and stops; `build_premium_change_report.ps1` writes its JSON and stops. There is no HTML
template in the repo and no invocation of Chrome anywhere in `scripts/`.

**Fix.** Highest-value thing to build. The JSON payload is already assembled and
well-shaped; it needs one HTML template and ~10 lines of Chrome invocation.

### D-04 · High · verified · ARCHITECTURE.md describes a different codebase
`ARCHITECTURE.md`, both diagrams and the phase table

References three scripts that do not exist (`snapshot_prices.ps1`, `import_csv.ps1`,
`render_dashboard.ps1`) and two views never built (`mv_set_arbitrage`, `mv_alerts`). The
phase table marks Phase 1 "active" while `views.sql` already implements Phase 2 and 3
analytics in full. The "How this connects to `pokemon/checklists/`" section describes a
local folder layout the repo split dissolved.

**Fix.** Regenerate both diagrams from the actual file list; mark built vs. planned views
distinctly; advance the phase table. This one *undersells* the work.

---

## B. Ingestion

Common thread: no script checks whether the previous step succeeded. `Invoke-Duck` never
inspects `$LASTEXITCODE`, no script sets `$ErrorActionPreference = 'Stop'`, and every seed
script prints a cheerful summary regardless. Several defects below are individually minor
but become serious because they fail silently.

### I-01 · Critical · Every path is hardcoded to one machine
`scripts/common.ps1:4-7`

```powershell
$script:DataRoot = "C:\Users\justd\OneDrive\Documents\Ultiworld\pokemon\pricing"
$script:DuckDb   = "C:\Users\justd\AppData\Local\...\DuckDB.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\duckdb.exe"
```

Nobody else can run this repo, and neither can you on a new machine. In a public repo it
also publishes your local directory structure and Windows username.

**Fix.** Default `DataRoot` to `$PSScriptRoot\..`, override via `$env:PTCG_DATA_ROOT`;
resolve DuckDB with `Get-Command duckdb` falling back to the pinned path.

### I-02 · Critical · verified · `seed_sets.ps1` cannot be re-run
`scripts/seed_sets.ps1:2` and `:51`

Header claims "Idempotent: re-running clears and reloads `dim_set`". It issues
`DELETE FROM dim_set`, but `dim_card.set_id` is a declared FK to `dim_set` and DuckDB
enforces it. Reproduced against the real schema:

```
> DELETE FROM dim_set;
Constraint Error: Violates foreign key constraint because key "set_id: sv1"
is still referenced by a foreign key in a different table.
```

Because `Invoke-Duck` ignores the exit code, the script prints its summary and exits 0
anyway. New sets silently stop arriving after the first run.
(The same test against `dim_pokemon` passes — `pokemon_key` carries no FK, so
`seed_pokemon.ps1:75` is fine.)

**Fix.** Replace delete-and-reload with the staged upsert `seed_cards.ps1` already uses.
Have `Invoke-Duck` throw on non-zero exit — that single change converts most of this
section from silent to loud.

### I-03 · High · Marketplace listing quantity written into the collection-inventory table
`scripts/import_tcgplayer_prices.ps1:359`, `:365-378`

One CSV column, `Total Quantity`, is written to two places with incompatible meanings: as
`fact_price.listing_count` (how many the market has listed) and as
`fact_inventory_snapshot.qty` (how many you own). Both cannot be right. ARCHITECTURE.md
notes this field is "seller-stock not total supply", suggesting the inventory reading is
intended — in which case `listing_count` is wrong, and every liquidity-flavoured reading
of that column is wrong with it.

Blast radius: `fact_inventory_snapshot` drives `mv_inventory_value`, `mv_set_completion`
and the headline collection-value number. It is also undocumented — the script header
describes it purely as a price importer.

**Fix.** Decide which meaning the column carries; write it to exactly one table; document
the side effect in the header.

### I-04 · High · Re-running `seed_cards.ps1` never picks up new cards
`scripts/seed_cards.ps1:38`, `:41`

Pages are cached forever and the loop terminates on `$count -lt $pageSize`. The final page
of a previous run was by definition short, so every later run reads that cached short page
and breaks, never requesting the page beyond it. `$total` is read from `totalCount` and
never compared to `$totalProcessed`, so nothing detects the shortfall.

**Fix.** Always refetch the last cached page; assert `$totalProcessed -eq $total` before
loading and throw if not. This directly blocks the roadmap — a trend pipeline that can't
ingest new sets won't track trends.

### I-05 · High · `price_high` is populated with the low price plus shipping
`scripts/import_tcgplayer_prices.ps1:358`

`TCG Low Price With Shipping` is mapped to `fact_price.price_high`, and `price_mid` — which
the schema documents — is hardcoded `NULL`. `mv_inventory_snapshot_history` then computes
`value_at_snapshot_high = SUM(qty * price_high)`, which is now "value at low-plus-shipping"
and can come out *below* `value_at_snapshot_market`.

**Fix.** Add a `price_low_with_shipping` column; leave `price_high` NULL until a source
provides a real high.

### I-06 · High · Cost basis never captured, so P&L is permanently NULL
`scripts/schema.sql:127`, `scripts/views.sql:920`

`unit_cost_paid` exists in the schema and `mv_inventory_value` computes `line_pl` from it,
but the only code path that inserts inventory rows omits the column. `line_pl` is NULL for
every row that will ever exist. For a collection tool, P&L is arguably the most valuable
single output, and it is one import away.

**Fix.** Optional cost-basis CSV importer keyed on `(card_id, variant_key, condition_id)`.
Even a hand-maintained file for the top 100 lines by value would make the column real.

### I-07 · Medium · Three different CSV parsers, one breaks on commas
`scripts/import_tcgplayer_prices.ps1:28-38`

The repo uses `Import-Csv` in two places, a careful `ConvertTo-CsvField` writer in
`common.ps1`, and a hand-rolled reader for the set lookup that splits on the first comma
and strips quotes manually — silently corrupting any set name containing a comma, while
parsing DuckDB CSV output that quotes such fields precisely because splitting is wrong.

**Fix.** Have DuckDB emit `-json` for these small lookups, or route through `Import-Csv`.
Promote one shared reader into `common.ps1`.

### I-08 · Medium · verified · 100 lines of ordered regex with no test
`scripts/seed_cards.ps1:48-153`

`Get-PokemonKey` is the most intricate code in the repo and everything Pokémon-level keys
off it. It is careful work — tag teams, regional forms, owner possessives, Delta Species,
gender symbols, set stamps, with "ORDER MATTERS" annotations. Nothing verifies it, and one
comment is provably wrong:

```powershell
$n = $n -replace '\s+d\s*$', ''   # delta symbol normalized to 'd' by step 2; strip trailing
```

`NFD("δ") == "δ"` — Unicode decomposition does not map Greek delta to Latin d. The explicit
U+03B4 strip two lines later is what actually handles those cards. The rule survives as a
live regex that strips a legitimate trailing `" d"`/`" D"` (PowerShell `-replace` is
case-insensitive by default). Harmless today; exactly the class of defect only a fixture
test catches.

**Fix.** A Pester file with 60–80 known `name → key` pairs: `Arceus & Dialga & Palkia-GX →
palkia`, `Alolan Muk-GX → muk`, `Shadow Rider Calyrex → calyrex`, `Lt. Surge's Pikachu →
pikachu`, `Nidoran♀ → nidoranf`.

### I-09 · Low · Inconsistent network hardening across seed scripts
`scripts/seed_sets.ps1:9`, `scripts/seed_pokemon.ps1:27`

`seed_cards.ps1` has exponential-backoff retries and deletes the partial file on failure.
The other two have neither. `Invoke-WebRequest -OutFile` writes a response body regardless
of content, so a rate-limit or error page gets cached as data and parsed as JSON next run.

**Fix.** Lift the retry block into `common.ps1` as `Invoke-CachedFetch`; validate the
response parses and contains a `data` array before it persists.

---

## C. Warehouse & analytics

Best-reasoned part of the project, so these are mostly consistency issues: the same concept
implemented several slightly different ways, plus calibration choices that are defensible
but undocumented and untestable.

### A-01 · High · verified · Views are locked to two snapshots
`scripts/views.sql:17-36`

`mv_snapshot_meta` labels the earliest snapshot `baseline`, the latest `current`, everything
between `intermediate`. Every downstream view filters to `role IN ('baseline','current')`.
The intermediate label is computed and never used. Loaded three snapshots into the real
schema:

```
2023-08-14  ->  baseline
2024-11-01  ->  intermediate   ← labelled, then filtered out by every view
2026-05-24  ->  current
```

Append-only facts are necessary for trend tracking but not sufficient: a third, fourth and
fifth snapshot change no output until the views stop keying off first-and-last. The file
header also hardcodes the two dates in prose, which will rot on the next import.

**Fix.** Give `mv_snapshot_meta` a dense `seq` and rewrite comparison views to take a
snapshot pair as a parameter (a DuckDB macro, or `compare_snapshots(from_seq, to_seq)`).
Then the same views serve week-over-week, month-over-month and full-history unchanged.

### A-02 · High · judgment · "Momentum" is a single difference across 2.75 years
`scripts/views.sql:806`, `scripts/build_premium_change_report.ps1:1`

Following A-01: `premium_delta`, `pct_change` and `mv_top_movers` are all two-point
differences. A card that tripled and crashed back is indistinguishable from one that never
moved; a card that spiked on the exact week of the current snapshot looks like a durable
trend. `composite_buy_score` multiplies undervaluation by this and calls it momentum.

ARCHITECTURE.md already reaches the right conclusion elsewhere — on the meta-relevance
signal it proposes "compute the signal at multiple snapshot dates and require stability".
That applies to every delta in the repo.

**Fix.** Until more snapshots exist, rename these columns to say what they are
(`change_2023_to_2026`, not `momentum`) and drop "trend" from the docs. Then treat
"collect a third snapshot" as the top roadmap item.

### A-03 · High · verified · The variant-priority ladder is duplicated 8× and two copies disagree
`scripts/views.sql`, 8 occurrences

Six copies use a three-rank ladder dumping every WOTC variant into `ELSE 9`; two —
`mv_rarity_index` and `mv_pokemon_premium` — use a five-rank ladder ranking `1stEdition`
above `unlimited`. Where the short ladder ties at 9 it falls through to `price_market DESC`,
so the two versions select different prices for the same card:

```
One WOTC Common: 1stEdition $2.00, unlimited $10.00
5-rank ladder (mv_rarity_index, mv_pokemon_premium):    picks 1stEdition  $2.00
3-rank ladder (mv_pokemon_premium_change, mv_buy_signals,
               mv_sell_signals, mv_set_completion, ...): picks unlimited  $10.00
```

Not hypothetical: `mv_buy_signals` multiplies its score by `premium_delta` from
`mv_pokemon_premium_change`, while `mv_pokemon_premium` reports that Pokémon's premium off a
different price basis. Two dashboard views can disagree about one card.

**Fix.** One `CREATE MACRO variant_priority(rarity, variant_key)` called from all eight
sites. Highest-leverage refactor in `views.sql` — removes ~120 lines and makes the ladder a
decision you can change in one place.

### A-04 · High · verified · The monotonic-decay gate tolerates DMG at 175% of NM
`scripts/views.sql:674`

The comment specifies "NM ≥ LP ≥ MP ≥ HP ≥ DMG within 15% slack". The code chains each
comparison off the *previous* tier rather than off NM, so slack compounds multiplicatively —
the real tolerance is 1.15⁴:

```
(lp <= nm*1.15 AND mp <= lp*1.15 AND hp <= mp*1.15 AND dmg <= hp*1.15)

NM $10.00  LP $11.50  MP $13.22  HP $15.21  DMG $17.49
  DMG/NM = 1.749   monotonic_ok = true   composite_score = 1.635 → classed 'meta'
```

The gate exists to discard cards whose condition prices are inverted by thin data. Instead
it passes them, scores them meta, and `mv_buy_signals` then *excludes* them — the noise
filter silently suppresses buy candidates.

**Fix.** Compare each tier against NM:
`lp <= nm*1.15 AND mp <= nm*1.15 AND hp <= nm*1.15 AND dmg <= nm*1.15`.
Re-run the empirical calibration in ARCHITECTURE.md afterwards — the published HP/NM cluster
figures were measured through this gate.

### A-05 · Medium · verified · Inventory history double-counts and drops simultaneously
`scripts/views.sql:949`

`mv_inventory_snapshot_history` joins prices on `fp.captured_at::DATE = i.snapshot_date`.
Both failure modes reproduced:

```
Two price imports on one calendar day — permitted, filenames carry HHMMSS,
and the import cleanup only deletes the exact matching timestamp:
  truth:  4 copies @ $2.00 = $8.00
  view:   total_copies=8, value=$16.00

Same view, INNER JOIN on price — a held card with no price that day:
  actually owned: 14 copies      counted by the view: 8
```

The headline collection-value series can double some lines and drop others at once, with no
column reporting the shortfall.

**Fix.** Resolve one price per `(card, variant, condition, date)` in a CTE first — latest
`captured_at` within the day wins — then `LEFT JOIN` it, and add a `priced_lines /
total_lines` coverage column.

### A-06 · Medium · verified · Set-level appreciation contaminated by coverage changes
`scripts/views.sql:250-280`

`mv_set_value.pct_change` compares `SUM(price)` at baseline against `SUM(price)` at current
over whatever cards happened to be priced in each. Different populations — and the view
reports both counts (`priced_baseline`, `priced_current`) without reconciling them:

```
baseline: 1 priced card, total $10.00
current : 2 priced cards, total $100.00
pct_change as computed = +900.0%
Reality: the one card priced in both snapshots did not move. $10 → $10.
```

`mv_pokemon_index` solves exactly this with its `current_matched` CTE. `mv_set_value` never
got the same treatment.

**Fix.** Port the `current_matched` pattern across. Keep unmatched totals as separate
columns — "what the set is worth now" and "how much comparable cards moved" are both useful
and are not the same number.

### A-07 · Medium · verified · `mv_artist_premium` does not control for rarity
`scripts/views.sql:543-575`

ARCHITECTURE.md promises "artist premium controlling for rarity" and the view's own header
asks about premium "after controlling for what their cards look like in the catalog". The
implementation divides each artist's median price by the catalog-wide median. No rarity
control exists — the CTE selects `c.rarity` at line 545 and never references it again, which
reads like the control was intended and left unwired.

Compounding it, the CTE filters `variant_key = 'normal'`. Special Illustration Rares, alt
arts and modern chase cards exist only as holofoil, so the artists best known for them are
represented by whichever ordinary non-foils they also drew, or excluded entirely.

**Fix.** Mirror `mv_pokemon_premium`: primary-variant price ÷ `(set, rarity)` cohort median,
then aggregate by artist. The machinery exists 40 lines up the file.

### A-08 · Medium · Set completion measured against a moving denominator
`scripts/views.sql:1007`

`completion_pct` divides distinct cards owned by `priced_cards_in_set` — cards carrying a
price in the current snapshot — falling back to `printed_total` only when null. Your
completion percentage moves when TCGplayer coverage moves; and because the numerator counts
owned cards whether priced or not, a set can report over 100% complete.

**Fix.** Divide by `printed_total` (or `total` for master-set completion); expose
`priced_cards_in_set / printed_total` as a separate `price_coverage_pct`.

### A-09 · Medium · Buy and sell signals described as mirrors but filter differently
`scripts/views.sql:745`, `:815`

`mv_sell_signals` is documented as a "mirror of `mv_buy_signals`". It is not: the buy view
requires a liquidity proxy (a played-condition price must exist) and excludes reliably-meta
cards; the sell view applies neither. Both omissions are arguable — you may want to sell
into meta demand before rotation — but neither is stated, so two dashboard lists built on
different foundations read as comparable.

**Fix.** Apply both filters symmetrically, or keep the asymmetry and say why in the header.

### A-10 · Medium · judgment · `composite_buy_score` dominated by its momentum term
`scripts/views.sql:806`

Score is `(1 - below_cohort_ratio) × (1 + clamp(premium_delta, 0, 5))`. The first factor is
bounded to ~0.2–0.8 given the `< 0.8` entry filter; the second ranges 1–6. The momentum term
swings the score ~6× against the undervaluation term's ~4×, so the ranking is mostly a
Pokémon-popularity ordering with a discount filter attached. And since `premium_delta` is
per-Pokémon, every card of a hot Pokémon gets an identical multiplier — the ranking only
discriminates *within* a Pokémon, not across them.

**Fix.** Standardise both terms (z-score or percentile-rank across the candidate set) and
combine additively with explicit named weights. Once a third snapshot exists, hold one out
and check whether the signals would have paid.

### A-11 · Low · verified · Supply modelling encoded as a set-name string match, in 5 places
`scripts/views.sql:335, 431, 514, 740, 851`

The promo-cohort exclusion — the repo's best analytical finding — is implemented as
`name ILIKE '%Promo%' OR name ILIKE '%Black Star%'`, repeated five times in two syntactic
forms (`NOT IN (subquery)` in the premium views, `JOIN ... WHERE` in the cohort CTEs). It
also under-matches: `import_tcgplayer_prices.ps1` already enumerates heterogeneous buckets it
cannot map — World Championship Decks, Prize Pack Series, Trainer Kits, Battle Academy,
McDonald's Collection, Blister Exclusives — none of which contain "Promo" in the set name.

**Fix.** Add `dim_set.supply_class` (`booster` / `promo` / `deck` / `bundle`), seed it once,
replace all five filters with `supply_class = 'booster'`. ARCHITECTURE.md already proposes a
hand-curated supply attribute as a future mitigation; this is that idea at set granularity.

---

## D. Smaller items

- **Hardcoded `'Pokémon'` literal** at `views.sql:723` and `:833`, against the codebase's own
  convention — `seed_cards.ps1:173` uses `StartsWith('Pok')` to dodge encoding drift and other
  views use `LIKE 'Pok%'`. If the file's encoding slips, those two filters match zero Pokémon
  and the buy/sell lists become Trainers-only.
- **No provenance on `mv_` tables.** Nothing records which snapshots or source revision a
  materialised table was built from, so stale is indistinguishable from fresh. Add `built_at`
  and the two `captured_at` values.
- **No transaction wrapper on `views.sql`.** Views are dropped then recreated with real
  interdependencies (`mv_buy_signals` reads `mv_meta_relevance` and
  `mv_pokemon_premium_change`). A mid-file failure leaves a half-rebuilt warehouse and, given
  the missing exit-code checks, no caller notices.
- **~15 scattered tuning constants** — cohort sizes 3/5/10, price floors $1/$2/$5, ratio gates
  0.8/1.5, meta bands 0.3/0.6, the 540-day window, the 15% slack — across 1,035 lines with no
  single place to see or tune them. A small `config` table read by the views would make the
  model's calibration legible.
- **Dead code and stale prose:** the unused `rowcount` window function in `mv_snapshot_meta`;
  `SET TimeZone = 'UTC'`, which does nothing for the naive timestamps this pipeline uses; the
  two snapshot dates hardcoded into the `views.sql` header.
- **No run-order documentation.** The correct sequence (`schema` → `seed_sets` →
  `seed_pokemon` → `seed_cards` → `import_tcgplayer_prices` → `views` → `build_dashboard`)
  matters — `seed_cards`' join-quality metric needs `dim_pokemon` to exist — and is written
  down nowhere.

---

## Remediation plan

Ordered by value per hour, not severity.

**1. Close the gap between the README and the code.** Fix or soften D-01 through D-03;
regenerate the diagrams. The most confident writing in the repo currently describes the parts
that aren't built, which undercuts the parts that are.
→ D-01, D-02, D-03, D-04

**2. Make it runnable by someone else.** Environment-driven paths, DuckDB discovered on PATH,
`Invoke-Duck` throwing on non-zero exit, `$ErrorActionPreference = 'Stop'`, and a QUICKSTART
with the run order.
→ I-01, I-02, I-09, run-order docs

**3. Ship the dashboard, and commit a synthetic sample.** Build the HTML template the JSON is
already shaped for, then generate one from fabricated inventory over real public price data
and commit it. `reports/` is gitignored for good reasons, so there is currently no way for a
reader to see any output at all.
→ D-03

**4. Get a fixture database and tests into CI.** A few hundred cards, three snapshots, checked
in as CSV. Load it, run `schema.sql` and `views.sql`, assert row counts and known values. That
harness is what would have caught A-03 through A-06 and is the precondition for changing any
scoring logic with confidence. Porting ingestion from PowerShell to Python would let it run on
a Linux runner — the SQL is already portable; ingestion alone pins this to Windows.
→ I-08, A-03, A-04, A-05, A-06

**5. Collapse the duplicated abstractions.** One `variant_priority` macro replacing eight
copies; `dim_set.supply_class` replacing five string matches; one curated fact view the trust
hierarchy actually flows through. ~150 lines lighter, tunable in one place per concept.
→ A-03, A-11, D-01

**6. Then make it a time series, and only then call it one.** Rewrite comparison views to take
a snapshot pair, collect on a schedule, hold out a snapshot to check whether the buy signals
would have paid. Genuinely blocked on steps 4 and 5, not on more data.
→ A-01, A-02, A-10

---

## What's already good — don't lose this in a refactor

- **The promo-cohort diagnosis.** Noticing that `(set_id, rarity)` cohorts assume homogeneous
  print runs, measuring the 400× intra-cohort spread in SVP, finding that 9.3% of buy signals
  were promo-set artifacts scoring *higher* than real ones, then quantifying the
  opposite-direction distortion in the premium views (Pikachu understated 25%, Arceus 26%) —
  with Charizard barely moving as a control, because its promos are chase cards not bulk. That
  control check is the part that shows real analytical instinct.
- **The condition-compression meta signal.** Inferring tournament relevance from HP/NM ratios
  using data already in `fact_price`, with a stated confounder (thin played-condition supply on
  recent cards) and a stability test to address it. A genuinely clever free signal, and the plan
  to cross-check it against Limitless data — treating disagreements as interesting rather than
  as failures — is the right instinct.
- **The apples-to-apples handling in `mv_pokemon_index`.** The `current_matched` CTE is exactly
  right. A-06 is a finding precisely because this pattern exists and wasn't applied everywhere.
- **Raw-first caching and quarantine-over-guess.** Correct instincts for dirty third-party data,
  properly implemented on the write side. D-02 is about finishing the read side.
- **The candour in ARCHITECTURE.md.** The known-limits section is more honest and specific than
  most production data documentation — survivorship bias, thin top-of-market pricing, meta
  confounds, each with evidence and a proposed mitigation. Several findings here are things that
  document already half-identifies.
