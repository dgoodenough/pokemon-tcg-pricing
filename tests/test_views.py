import pytest

from conftest import BASELINE, CURRENT


def test_set_value_counts_holofoil_only_cards(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_card("base1-58", "Pikachu", "Common")
    db.add_price("base1-4", "holofoil", 400)
    db.add_price("base1-58", "normal", 2)
    db.add_price("base1-58", "reverseHolofoil", 9)  # a second variant must not count twice
    db.build_views()
    v = db.one("SELECT * FROM mv_set_value")
    assert (float(v["total_value_current"]), v["priced_current"]) == (402, 2)


def test_set_value_change_is_like_for_like(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_card("base1-58", "Pikachu", "Common")
    db.add_card("base1-2", "Blastoise", "Rare Holo")
    db.add_card("base1-60", "Ponyta", "Common")
    db.add_price("base1-4", "holofoil", 200, BASELINE)
    db.add_price("base1-4", "holofoil", 400)
    # Normal price missing from the baseline: compare reverse with reverse, not with normal.
    db.add_price("base1-58", "reverseHolofoil", 10, BASELINE)
    db.add_price("base1-58", "reverseHolofoil", 20)
    db.add_price("base1-58", "normal", 1)
    # In one snapshot only: counts toward that total, never toward the change.
    db.add_price("base1-2", "holofoil", 1000)
    db.add_price("base1-60", "normal", 5, BASELINE)
    db.build_views()
    v = db.one("SELECT * FROM mv_set_value")
    assert (float(v["total_value_baseline"]), float(v["total_value_current"])) == (215, 1401)
    assert (float(v["total_value_baseline_matched"]), float(v["total_value_current_matched"])) == (210, 420)
    assert (v["matched_cards"], v["pct_change"]) == (2, 100.0)


def test_top_movers_includes_holofoil_only_cards(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_price("base1-4", "holofoil", 200, BASELINE)
    db.add_price("base1-4", "holofoil", 400)
    db.build_views()
    assert db.rows("SELECT card_id, variant_key, pct_change FROM mv_top_movers") == [("base1-4", "holofoil", 100.0)]


def test_indexes_do_not_compare_different_variants(db):
    for n in range(1, 6):
        db.add_card(f"base1-{n}", "Pikachu", "Common")
        db.add_price(f"base1-{n}", "reverseHolofoil", 10, BASELINE)
        db.add_price(f"base1-{n}", "reverseHolofoil", 10)
        db.add_price(f"base1-{n}", "normal", 1)
    db.build_views()
    assert db.rows("SELECT weighted_pct_change FROM mv_rarity_index") == [(0.0,)]
    assert db.rows("SELECT pct_change FROM mv_pokemon_index") == [(0.0,)]


@pytest.mark.parametrize(
    "rarity, prices, expected",
    [
        ("Rare Holo", {"unlimitedHolofoil": 50, "nonHoloDeck": 90}, "unlimitedHolofoil"),
        ("Common", {"unlimited": 5, "cosmosHolofoil": 20}, "unlimited"),
        ("Rare Holo", {"holofoil": 400, "shadowlessHolofoil": 900}, "holofoil"),
        ("Common", {"normal": 2, "shadowless": 12}, "normal"),
        ("Rare Holo", {"shadowlessHolofoil": 900, "stampedPromo": 999}, "shadowlessHolofoil"),
    ],
)
def test_primary_variant_is_the_same_in_every_view(db, rarity, prices, expected):
    for n in range(1, 6):
        db.add_card(f"base1-{n}", "Pikachu", rarity)
        for variant, price in prices.items():
            db.add_price(f"base1-{n}", variant, price)
    db.con.execute(
        "INSERT INTO fact_inventory_snapshot (snapshot_date, card_id, variant_key, condition_id, qty)"
        " VALUES (DATE '2026-05-24', 'base1-1', ?, 'NM', 1)",
        [expected],
    )
    db.build_views()
    want = prices[expected]
    assert db.rows("SELECT DISTINCT variant_key FROM mv_primary_price") == [(expected,)]
    for column, view in [
        ("total_value_current / 5", "mv_set_value"),
        ("total_set_value_nm / 5", "mv_set_completion"),
        ("max_card_current", "mv_pokemon_index"),
        ("max_price", "mv_pokemon_premium"),
        ("max_price", "mv_pokemon_premium_by_rarity"),
    ]:
        assert [float(r[0]) for r in db.rows(f"SELECT {column} FROM {view}")] == [want], view


def test_signals_use_the_primary_variant(db):
    for n, price in enumerate([10, 100, 100, 100, 100, 100, 300], start=1):
        db.add_card(f"base1-{n}", "Pikachu", "Rare Holo")
        db.add_price(f"base1-{n}", "unlimitedHolofoil", price)
        db.add_price(f"base1-{n}", "unlimitedHolofoil", price / 2, condition="LP")
        db.add_price(f"base1-{n}", "nonHoloDeck", 999)  # outranked, though dearer
    db.build_views()
    assert db.rows("SELECT card_id, variant_key FROM mv_buy_signals") == [("base1-1", "unlimitedHolofoil")]
    assert db.rows("SELECT card_id, variant_key FROM mv_sell_signals") == [("base1-7", "unlimitedHolofoil")]


def test_single_snapshot_is_current(db):
    db.add_card("base1-58", "Pikachu", "Common")
    db.add_price("base1-58", "normal", 2)
    db.build_views()
    assert db.rows("SELECT role FROM mv_snapshot_meta") == [("current",)]
    v = db.one("SELECT * FROM mv_set_value")
    assert (float(v["total_value_current"]), v["priced_baseline"], v["pct_change"]) == (2, 0, None)
    assert db.rows("SELECT * FROM mv_top_movers") == []


def test_snapshot_roles_with_three_snapshots(db):
    db.add_card("base1-58", "Pikachu", "Common")
    for at in (BASELINE, "2025-01-01 00:00:00", CURRENT):
        db.add_price("base1-58", "normal", 2, at)
    db.build_views()
    roles = db.rows("SELECT role FROM mv_snapshot_meta ORDER BY captured_at")
    assert roles == [("baseline",), ("intermediate",), ("current",)]


def own(db, card_id, variant, qty, condition="NM"):
    db.con.execute(
        "INSERT INTO fact_inventory_snapshot (snapshot_date, card_id, variant_key, condition_id, qty)"
        " VALUES (DATE '2026-05-24', ?, ?, ?, ?)",
        [card_id, variant, condition, qty],
    )


HISTORY = "SELECT total_copies, unpriced_copies, value_at_snapshot_market::DOUBLE FROM mv_inventory_snapshot_history"


def test_history_uses_the_latest_capture_of_the_day(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_price("base1-4", "holofoil", 300, "2026-05-24 09:00:00")
    db.add_price("base1-4", "holofoil", 400, "2026-05-24 18:00:00")
    db.add_price("base1-4", "holofoil", 999, "2026-05-25 00:00:00")
    own(db, "base1-4", "holofoil", 2)
    db.build_views()
    assert db.rows(HISTORY) == [(2, 0, 800.0)]


def test_history_counts_copies_without_a_price(db):
    db.add_card("base1-4", "Charizard", "Rare Holo")
    db.add_card("base1-58", "Pikachu", "Common")
    db.add_price("base1-4", "holofoil", 400)
    db.add_price("base1-58", "normal", None)
    own(db, "base1-4", "holofoil", 1)
    own(db, "base1-4", "holofoil", 5, "LP")  # no price row
    own(db, "base1-58", "normal", 3)  # price row without a market price
    db.build_views()
    assert db.rows(HISTORY) == [(9, 8, 400.0)]


def test_a_second_price_source_does_not_repeat_cards(db):
    for n in range(1, 11):
        db.add_card(f"base1-{n}", "Pikachu", "Common")
        for condition, price in {"NM": 10, "LP": 9, "MP": 8, "HP": 7, "DMG": 6}.items():
            db.add_price(f"base1-{n}", "normal", price, condition=condition)
        db.add_price(f"base1-{n}", "reverseHolofoil", 20)
    db.con.execute("UPDATE dim_card SET artist = 'Someone'")
    own(db, "base1-1", "normal", 1)
    db.build_views()
    views = [r[0] for r in db.rows("SELECT table_name FROM information_schema.tables WHERE table_name LIKE 'mv_%'")]
    before = {v: db.rows(f"SELECT * FROM {v} ORDER BY ALL") for v in views}
    db.con.execute(
        "INSERT INTO fact_price (captured_at, card_id, variant_key, condition_id, source_id, price_market)"
        " SELECT captured_at, card_id, variant_key, condition_id, 'ebay', price_market * 3 FROM fact_price"
    )
    db.build_views()
    after = {v: db.rows(f"SELECT * FROM {v} ORDER BY ALL") for v in views}
    assert [v for v in views if after[v] != before[v]] == []
    assert before["mv_artist_premium"] and before["mv_meta_relevance"] and before["mv_inventory_value"]
