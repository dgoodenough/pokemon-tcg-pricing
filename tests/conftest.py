"""Shared helpers: databases built from the real schema.sql / views.sql, with made-up rows."""
import csv
import re
from pathlib import Path

import duckdb
import pytest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
IMPORTER = SCRIPTS / "import_tcgplayer_prices.ps1"

BASELINE = "2023-08-14 01:47:00"
CURRENT = "2026-05-24 12:59:00"


def read(name):
    return (SCRIPTS / name).read_text(encoding="utf-8")


class Db:
    def __init__(self, tmp_path):
        self.tmp_path = tmp_path
        self.con = duckdb.connect()
        self.con.execute(read("schema.sql"))

    def rows(self, sql):
        return self.con.execute(sql).fetchall()

    def one(self, sql):
        """The single row of a query, as a dict."""
        cur = self.con.execute(sql)
        names = [d[0] for d in cur.description]
        found = cur.fetchall()
        assert len(found) == 1, found
        return dict(zip(names, found[0]))

    def add_set(self, set_id, name):
        self.con.execute(
            "INSERT INTO dim_set (set_id, name, release_date) VALUES (?, ?, DATE '1999-01-09')", [set_id, name]
        )

    def add_card(self, card_id, name, rarity, set_id="base1", number=None):
        self.con.execute(
            "INSERT INTO dim_card (card_id, set_id, number, name, rarity, supertype, pokemon_key)"
            " VALUES (?, ?, ?, ?, ?, 'Pokémon', ?)",
            [card_id, set_id, number or card_id.split("-")[1], name, rarity, name.lower()],
        )

    def add_price(self, card_id, variant, price, at=CURRENT, condition="NM"):
        self.con.execute(
            "INSERT INTO fact_price (captured_at, card_id, variant_key, condition_id, source_id, price_market)"
            " VALUES (?, ?, ?, ?, 'tcgplayer', ?)",
            [at, card_id, variant, condition, price],
        )

    def build_views(self):
        self.con.execute(read("views.sql"))

    def run_import(self, staged, at=CURRENT):
        """Run the SQL text inside the importer, against a staging CSV of `staged` dicts."""
        script = IMPORTER.read_text(encoding="utf-8")
        header = re.search(r"\.Add\('(row_id,[^']+)'\)", script).group(1).split(",")
        path = self.tmp_path / "stage.csv"
        with path.open("w", newline="", encoding="utf-8") as f:
            writer = csv.DictWriter(f, header)
            writer.writeheader()
            writer.writerows(staged)
        for block in ("cleanup", "sql"):
            text = re.search(rf'^\${block} = @"\n(.*?)\n"@', script, re.S | re.M).group(1)
            text = text.replace("$captureAt", at)
            text = text.replace(r"$($stagingCsv -replace '\\','/')", path.as_posix())
            assert "$" not in text and "`" not in text, "unhandled PowerShell expression in the importer SQL"
            self.con.execute(text)


@pytest.fixture
def db(tmp_path):
    d = Db(tmp_path)
    d.add_set("base1", "Base")
    return d


def staged(row_id, variant, market, qty=0, **over):
    """One staging row, as the importer's first pass writes it."""
    row = {
        "row_id": row_id,
        "set_name_raw": "Base Set",
        "set_id_guessed": "base1",
        "number_raw": "004/102",
        "number_norm": "4",
        "product_name": "Charizard",
        "variant_key": variant,
        "condition_id_guessed": "NM",
        "condition_raw": "Near Mint",
        "market": market,
        "low": market,
        "low_with_ship": market,
        "total_qty": qty,
    }
    return {**row, **over}
