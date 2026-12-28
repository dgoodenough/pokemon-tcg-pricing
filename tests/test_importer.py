import datetime

import pytest

from conftest import CURRENT, read, staged

SHADOWLESS = {"set_name_raw": "Base Set (Shadowless)"}


@pytest.fixture
def db(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_card("base1-58", "Pikachu", "Common")
    db.add_card("base1-H1", "Not A Number", "Common")
    return db


def prices(db):
    return {(c, v): float(p) for c, v, p in db.rows("SELECT card_id, variant_key, price_market FROM fact_price")}


def inventory(db):
    return {
        (c, v): q for c, v, q in db.rows("SELECT card_id, variant_key, qty FROM fact_inventory_snapshot")
    }


def test_shadowless_stays_apart_from_base_set(db):
    common = {"number_norm": "58", "product_name": "Pikachu"}
    db.run_import([
        staged(1, "holofoil", 400, 1),
        staged(2, "unlimitedHolofoil", 900, 2, **SHADOWLESS),
        staged(3, "1stEditionHolofoil", 5000, 1, **SHADOWLESS),
        staged(4, "normal", 3, 4, **common),
        staged(5, "unlimited", 15, 5, **common, **SHADOWLESS),
        staged(6, "1stEdition", 60, 6, **common, **SHADOWLESS),
    ])
    assert prices(db) == {
        ("base1-4", "holofoil"): 400,
        ("base1-4", "shadowlessHolofoil"): 900,
        ("base1-4", "1stEditionHolofoil"): 5000,
        ("base1-58", "normal"): 3,
        ("base1-58", "shadowless"): 15,
        ("base1-58", "1stEdition"): 60,
    }
    assert inventory(db) == {
        ("base1-4", "holofoil"): 1,
        ("base1-4", "shadowlessHolofoil"): 2,
        ("base1-4", "1stEditionHolofoil"): 1,
        ("base1-58", "normal"): 4,
        ("base1-58", "shadowless"): 5,
        ("base1-58", "1stEdition"): 6,
    }


@pytest.mark.parametrize("raw, stored", [("holofoil", "shadowlessHolofoil"), ("normal", "shadowless")])
def test_shadowless_and_base_set_with_the_same_printing_label(db, raw, stored):
    db.run_import([staged(1, raw, 400, 1), staged(2, raw, 900, 2, **SHADOWLESS)])
    assert prices(db) == {("base1-4", raw): 400, ("base1-4", stored): 900}
    assert inventory(db) == {("base1-4", raw): 1, ("base1-4", stored): 2}


@pytest.mark.parametrize("reverse", [False, True])
def test_same_key_rows_combine_the_same_way_in_any_order(db, reverse):
    rows = [
        staged(30, "holofoil", "", 4, product_name="Charizard (Unpriced)", low="1.00"),
        staged(20, "holofoil", 450, 2, product_name="Charizard (Error)"),
        staged(10, "holofoil", 400, 1),
    ]
    db.run_import(rows[::-1] if reverse else rows)
    assert prices(db) == {("base1-4", "holofoil"): 400}
    assert db.rows("SELECT price_low, listing_count FROM fact_price") == [(400, 7)]  # one whole row, not a blend
    assert inventory(db) == {("base1-4", "holofoil"): 7}
    report = db.rows("SELECT row_id, price_rank FROM keyed_tcg WHERE rows_in_key > 1 ORDER BY price_rank")
    assert report == [("10", 1), ("20", 2), ("30", 3)]


def test_reimport_is_idempotent(db):
    rows = [
        staged(1, "holofoil", 400, 1),
        staged(2, "holofoil", 450, 2, product_name="Charizard (Error)"),
        staged(3, "holofoil", 900, 2, **SHADOWLESS),
        staged(4, "normal", 1, 0, set_id_guessed="", product_name="Unknown"),
    ]
    tables = ("fact_price", "fact_inventory_snapshot")
    db.run_import(rows)
    first = [sorted(db.rows(f"SELECT * FROM {t}"), key=str) for t in tables]
    db.run_import(rows)
    assert [sorted(db.rows(f"SELECT * FROM {t}"), key=str) for t in tables] == first
    assert db.rows("SELECT external_id FROM card_alias") == [("4",)]


def test_reimport_repairs_a_snapshot_loaded_before_shadowless_existed(db):
    # What the old importer left behind: Shadowless copies filed as unlimitedHolofoil,
    # and a database without the shadowless variants.
    db.con.execute("DELETE FROM dim_variant WHERE variant_key LIKE 'shadowless%'")
    day = datetime.date(2026, 5, 24)
    db.con.executemany(
        "INSERT INTO fact_inventory_snapshot VALUES (?, ?, ?, 'NM', ?, ?, NULL)",
        [
            (day, "base1-4", "unlimitedHolofoil", 2, None),
            (day, "base1-4", "holofoil", 9, 100),  # still in the file: updated, cost kept
            (day, "base1-58", "normal", 3, None),  # not in the file: left alone
            (datetime.date(2025, 1, 1), "base1-4", "unlimitedHolofoil", 2, None),  # other date
        ],
    )
    db.add_price("base1-4", "unlimitedHolofoil", 900)

    db.con.execute(read("schema.sql"))
    db.run_import([staged(1, "holofoil", 400, 1), staged(2, "unlimitedHolofoil", 900, 2, **SHADOWLESS)])

    assert prices(db) == {("base1-4", "holofoil"): 400, ("base1-4", "shadowlessHolofoil"): 900}
    rows = db.rows(
        "SELECT card_id, variant_key, qty, unit_cost_paid FROM fact_inventory_snapshot"
        " WHERE snapshot_date = DATE '2026-05-24' ORDER BY ALL"
    )
    assert rows == [
        ("base1-4", "holofoil", 1, 100),
        ("base1-4", "shadowlessHolofoil", 2, None),
        ("base1-58", "normal", 3, None),
    ]
    assert db.rows("SELECT COUNT(*) FROM fact_inventory_snapshot") == [(4,)]


def test_shared_card_number_is_resolved_by_name(db):
    # Celebrations Classic Collection has four cards numbered 15.
    db.add_set("cel25c", "Celebrations: Classic Collection")
    db.add_card("cel25c-15_A1", "Venusaur", "Classic Collection", "cel25c", "15")
    db.add_card("cel25c-15_A2", "Here Comes Team Rocket!", "Classic Collection", "cel25c", "15")
    db.add_card("cel25c-15_A4", "Claydol", "Classic Collection", "cel25c", "15")
    where = {"set_id_guessed": "cel25c", "number_norm": "15", "set_name_raw": "Celebrations: Classic Collection"}
    db.run_import([
        staged(1, "holofoil", 20, 1, product_name="Venusaur", **where),
        staged(2, "holofoil", 8, 2, product_name="Claydol ex", **where),
        staged(3, "holofoil", 5, 3, product_name="Something Else", **where),
    ])
    assert prices(db) == {("cel25c-15_A1", "holofoil"): 20, ("cel25c-15_A4", "holofoil"): 8}
    assert inventory(db) == {("cel25c-15_A1", "holofoil"): 1, ("cel25c-15_A4", "holofoil"): 2}
    assert db.rows("SELECT external_id FROM card_alias") == [("3",)]


def test_shadowless_reaches_the_views(db):
    db.run_import([staged(1, "holofoil", 400, 1), staged(2, "holofoil", 900, 2, **SHADOWLESS)])
    db.build_views()
    assert float(db.one("SELECT total_value_current AS v FROM mv_set_value")["v"]) == 400
    owned = db.one("SELECT total_copies_owned, owned_value FROM mv_set_completion")
    assert (owned["total_copies_owned"], float(owned["owned_value"])) == (3, 2200)


MORNING, EVENING = "2026-05-24 09:00:00", "2026-05-24 18:00:00"
ORDERS = ["ME", "EM", "MEM", "MEME"]


@pytest.mark.parametrize("order", ORDERS)
@pytest.mark.parametrize(
    "morning, evening, expected",
    [
        ([staged(1, "holofoil", 400, 3)], [staged(1, "holofoil", 400, 1)], {"holofoil": 1}),
        # Sold during the day: the evening export lists the card with zero copies.
        ([staged(1, "holofoil", 400, 1)], [staged(1, "holofoil", 400, 0)], {}),
        # A blank quantity says nothing, so the morning's count stands.
        ([staged(1, "holofoil", 400, 1)], [staged(1, "holofoil", 400, "")], {"holofoil": 1}),
        # The re-import repair must not take the evening's Base Set copies for misfiled ones.
        (
            [staged(2, "holofoil", 900, 2, **SHADOWLESS)],
            [staged(1, "holofoil", 400, 2)],
            {"holofoil": 2, "shadowlessHolofoil": 2},
        ),
    ],
)
def test_latest_export_of_the_day_decides_quantity(db, order, morning, evening, expected):
    for when in order:
        db.run_import(*((morning, MORNING) if when == "M" else (evening, EVENING)))
    assert inventory(db) == {("base1-4", v): q for v, q in expected.items()}


def test_zero_quantity_keeps_inventory_no_export_wrote(db):
    db.con.execute("INSERT INTO fact_inventory_snapshot VALUES (DATE '2026-05-24', 'base1-4', 'holofoil', 'NM', 5, 80, 'by hand')")
    for at in (MORNING, EVENING):
        db.run_import([staged(1, "holofoil", 400, 0)], at)
    assert inventory(db) == {("base1-4", "holofoil"): 5}
