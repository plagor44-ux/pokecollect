"""
#124: Ziffern, die `isdigit()` kennt, `int()` aber nicht.

`str.isdigit()` ist auch für hochgestellte („¹") und eingekreiste („①")
Ziffern wahr, `int()` lehnt sie ab; dazu wirft `int()` bei mehr als 4300
Stellen (Standard von `sys.get_int_max_str_digits`). Eine Prüfung per
`isdigit()` vor `int()` ließ beides durch, an zwei Türen:

- Scan: `POST /scan/resolve` nimmt die Nummer direkt vom Client. Trug der
  Nenner solche Zeichen und war kein Set lesbar, endete der Aufruf im 500er.
- Katalog: Eine localId mit solchen Zeichen aus TCGdex brach den Index-Lauf an
  dieser Karte ab; die Karten danach kamen nicht mehr in den Katalog.

Erfundene Sets, Karten und Nummern. Netzfrei: TCGdex ist gemockt.
"""

import asyncio

import pytest

from app.database import SessionLocal
from app.models.tcgdex_catalog import TcgdexCatalog
from app.services import catalog as catalog_svc
from app.services import tcgdex
from app.services.tcgdex import CardCount, TcgdexSetBrief


async def _kein_netz(*a, **k):
    raise AssertionError("ohne Set und Namen darf der Resolver TCGdex nicht fragen")


@pytest.mark.parametrize("nummer", [
    pytest.param("12/¹⁶⁵", id="hochgestellt"),
    pytest.param("7/①", id="eingekreist"),
    pytest.param("1/" + "9" * 5000, id="ueber-der-stellen-grenze-von-int"),
    # Genau an der Grenze ergibt int() noch eine Zahl, und die geht als Nenner
    # in die Set-Abfrage (card_count_official ist int4). Die Abfrage darf daran
    # nicht scheitern — sie findet nur kein Set.
    pytest.param("1/" + "9" * 4300, id="genau-an-der-stellen-grenze"),
])
def test_resolve_verwirft_unlesbaren_nenner_statt_500(client, monkeypatch, nummer):
    # Ohne Set und Namen bleibt nur der Nummer-nur-Pfad, und der braucht einen
    # Nenner. Ist der unlesbar, endet die Auflösung ohne Treffer und ohne Netz.
    monkeypatch.setattr(tcgdex, "fetch_card_by_set_multilang", _kein_netz)
    monkeypatch.setattr(tcgdex, "search_cards", _kein_netz)
    monkeypatch.setattr(tcgdex, "get_card", _kein_netz)

    r = client.post("/api/v1/scan/resolve", json={"number": nummer, "language": "DE"})

    assert r.status_code == 200, r.text[:300]
    body = r.json()
    assert body["match"] is None
    assert "set" in body["uncertain_fields"]
    assert body["suggested"]["karten_nr"] == nummer   # Rohwert bleibt sichtbar


@pytest.mark.parametrize("local_id, zahl", [
    ("007", 7),
    # Was int() vor #124 schon verstand, gilt weiter: kein Rückfall auf ASCII.
    ("００７", 7),
    ("٣", 3),
    ("2147483647", 2**31 - 1),    # größter Wert der Spalte local_id_num (int4)
    ("2147483648", None),         # passt nicht in die Spalte
    ("0¹²", None),
    ("①", None),
    ("-5", None),
    ("1_0", None),
    (" 7", None),
    pytest.param("9" * 5000, None, id="ueber-der-stellen-grenze-von-int"),
    ("", None),
    (None, None),
])
def test_num_feste_faelle(local_id, zahl):
    assert catalog_svc._num(local_id) == zahl


_KARTEN = ("ZZ124-a", "ZZ124-b", "ZZ124-c")


def _aufraeumen(db):
    db.rollback()   # nach einem Wurf mitten im Lauf hängt sonst ein halber Datensatz
    for cid in _KARTEN:
        row = db.get(TcgdexCatalog, cid)
        if row:
            db.delete(row)
    db.commit()


def test_katalog_index_ueberlebt_localid_mit_hochgestellter_ziffer(client, monkeypatch):
    async def fake_get_sets(region):
        return ([TcgdexSetBrief(id="ZZ124", name="Testset 124",
                                cardCount=CardCount(official=2, total=2))]
                if region == "ja" else [])

    async def fake_get_set(sid, lang):
        if sid == "ZZ124":
            # Die unlesbare Karte zuerst: Vorher brach der Lauf an ihr ab, und
            # die zweite kam nie in den Katalog.
            # Die dritte ist eine Zahl, aber größer als die Spalte local_id_num
            # (int4) fasst: Vorher scheiterte der Lauf daran beim Commit.
            return {"serie": {"id": "ZZ"}, "cards": [
                {"id": "ZZ124-a", "name": "Testmon A", "localId": "0¹²"},
                {"id": "ZZ124-b", "name": "Testmon B", "localId": "007"},
                {"id": "ZZ124-c", "name": "Testmon C", "localId": "99999999999"},
            ]}
        return {}

    monkeypatch.setattr(tcgdex, "get_sets", fake_get_sets)
    monkeypatch.setattr(tcgdex, "get_set", fake_get_set)

    db = SessionLocal()
    try:
        _aufraeumen(db)
        rc, _ = asyncio.run(catalog_svc._index_region_cards(db, "ja", {}))

        a = db.get(TcgdexCatalog, "ZZ124-a")
        b = db.get(TcgdexCatalog, "ZZ124-b")
        c = db.get(TcgdexCatalog, "ZZ124-c")
        assert rc == 3
        assert a is not None and a.local_id == "0¹²"   # Rohwert bleibt erhalten
        assert a.local_id_num is None                   # keine Zahl → sortiert hinten
        assert b is not None and b.local_id_num == 7
        assert c is not None and c.local_id == "99999999999"
        assert c.local_id_num is None
    finally:
        _aufraeumen(db)
        db.close()
