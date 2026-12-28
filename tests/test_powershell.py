"""Runs the real import script end to end under PowerShell. Skipped where pwsh is missing."""
import csv
import os
import re
import shutil
import subprocess
import sys

import duckdb
import pytest

from conftest import IMPORTER, read

PWSH = shutil.which("pwsh")
pytestmark = pytest.mark.skipif(not PWSH, reason="pwsh is not installed: PowerShell code NOT executed")

# Stands in for the DuckDB CLI, covering the two call shapes the scripts use.
CLI = f"""#!{sys.executable}
import csv, sys, duckdb
args = [a for a in sys.argv[1:] if a != "-csv"]
con = duckdb.connect(args[0])
sql = args[1]
if sql.startswith(".read "):
    sql = open(sql[6:].strip().strip("'"), encoding="utf-8").read()
for statement in duckdb.extract_statements(sql):
    con.execute(statement)
    if con.description:
        out = csv.writer(sys.stdout, lineterminator="\\n")
        out.writerow([d[0] for d in con.description])
        out.writerows(con.fetchall())
"""


@pytest.fixture
def project(tmp_path):
    (tmp_path / "raw").mkdir()
    cli = tmp_path / "duckdb"
    cli.write_text(CLI)
    cli.chmod(0o755)
    common = read("common.ps1")
    for name, value in {"DataRoot": tmp_path, "DuckDb": cli}.items():
        common, n = re.subn(rf'(?m)^(\$script:{name}\s*=).*$', lambda m: f"{m[1]} '{value}'", common)
        assert n == 1
    (tmp_path / "common.ps1").write_text(common, encoding="utf-8")
    shutil.copy(IMPORTER, tmp_path / "import.ps1")
    return tmp_path


def run_import(project):
    export = project / "TCGplayer__Pricing_Custom_Export_20260524_125900.csv"
    header = ["TCGplayer Id", "Product Line", "Set Name", "Product Name", "Number", "Condition",
              "TCG Market Price", "TCG Direct Low", "TCG Low Price With Shipping", "TCG Low Price", "Total Quantity"]
    lines = [
        [1, "Pokemon", "Base Set", "Charizard", "004/102", "Near Mint Holofoil", 400, "", 1, 390, 1],
        [2, "Pokemon", "Base Set (Shadowless)", "Charizard", "004/102", "Near Mint Unlimited Holofoil", 900, "", 1, 890, 2],
        [3, "Pokemon", "Base Set (Shadowless)", "Charizard", "004/102", "Near Mint 1st Edition Holofoil", 5000, "", 1, 4900, 0],
        [4, "Pokemon", "Base Set (Shadowless)", "Charizard", "004/102", "Near Mint", 700, "", 1, 690, 0],
        [5, "Magic", "Base Set", "Not Pokemon", "004/102", "Near Mint", 1, "", 1, 1, 9],
    ]
    with export.open("w", newline="", encoding="utf-8") as f:
        csv.writer(f).writerows([header, *lines])
    return subprocess.run(
        [PWSH, "-NoProfile", "-File", project / "import.ps1", "-CsvPath", export],
        capture_output=True, text=True, timeout=120,
        env={**os.environ, "POWERSHELL_TELEMETRY_OPTOUT": "1"},
    )


def setup_db(project, schema):
    with duckdb.connect(str(project / "pipeline.duckdb")) as con:
        con.execute(schema)
        con.execute("INSERT INTO dim_set (set_id, name) VALUES ('base1', 'Base')")
        con.execute("INSERT INTO dim_card (card_id, set_id, number, name) VALUES ('base1-4', 'base1', '4', 'Charizard')")


def test_import_script_end_to_end(project):
    setup_db(project, read("schema.sql"))
    for _ in range(2):
        done = run_import(project)
        assert done.returncode == 0 and not done.stderr, done.stdout + done.stderr
    with duckdb.connect(str(project / "pipeline.duckdb")) as con:
        found = con.execute("SELECT variant_key, price_market::DOUBLE FROM fact_price ORDER BY ALL").fetchall()
        owned = con.execute("SELECT variant_key, qty FROM fact_inventory_snapshot ORDER BY ALL").fetchall()
    assert found == [("1stEditionHolofoil", 5000), ("holofoil", 400), ("shadowless", 700), ("shadowlessHolofoil", 900)]
    assert owned == [("holofoil", 1), ("shadowlessHolofoil", 2)]


def test_import_script_stops_before_deleting_if_schema_is_old(project):
    setup_db(project, read("schema.sql"))
    with duckdb.connect(str(project / "pipeline.duckdb")) as con:
        con.execute("DELETE FROM dim_variant WHERE variant_key LIKE 'shadowless%'")
        con.execute("INSERT INTO fact_price (captured_at, card_id, variant_key, condition_id, source_id)"
                    " VALUES (TIMESTAMP '2026-05-24 12:59:00', 'base1-4', 'holofoil', 'NM', 'tcgplayer')")
    done = run_import(project)
    assert done.returncode != 0 and "schema.sql" in done.stderr
    with duckdb.connect(str(project / "pipeline.duckdb")) as con:
        assert con.execute("SELECT COUNT(*) FROM fact_price").fetchall() == [(1,)]
