# app/services/gold/gold_report.py
"""
Datos de Gold con la misma forma que los de los demás juegos, para reutilizar
los reportes PDF y Excel. Se agregan el estado del pago y los valores.
"""
from typing import Any, Dict, List, Optional

from app.services.admin.report_data import (
    _colombia_time, _time_12h, current_round_text, fmt_number, number_holders,
    round_rows, round_stats,
)
from app.services.gold.gold_service import (
    DIGITS, PLACES, STATUS_LABELS, hits, hits_text, hits_total, money,
)
from app.services.admin.report_data import game_detail


def list_gold_report_games(
    conn, state: str = "active", game_id: Optional[int] = None
) -> List[Dict[str, Any]]:
    """Juegos Gold con reservas. Con game_id se ignora el estado."""
    if game_id is not None:
        state = "all"
    with conn.cursor() as cur:
        cur.execute("""
            SELECT g.id,
                   COALESCE(l.name, g.lottery_name, ''),
                   g.scheduled_date,
                   g.scheduled_time,
                   g.winning_number,
                   g.price_per_number,
                   MIN(t.created_at) FILTER (WHERE t.status <> 'rejected'),
                   MAX(t.created_at) FILTER (WHERE t.status <> 'rejected'),
                   COUNT(t.id) FILTER (WHERE t.status = 'approved'),
                   COUNT(t.id) FILTER (WHERE t.status = 'pending'),
                   COUNT(t.id) FILTER (WHERE t.status = 'rejected'),
                   COALESCE(SUM(t.amount) FILTER (WHERE t.status = 'approved'), 0),
                   COALESCE(SUM(t.amount) FILTER (WHERE t.status = 'pending'), 0),
                   g.prize, g.prize2, g.prize3,
                   g.winning_number2, g.winning_number3
            FROM public.gold_games g
            JOIN public.gold_tickets t ON t.game_id = g.id
            LEFT JOIN public.lotteries l ON l.id = g.lottery_id
            WHERE (CAST(%(gid)s AS INTEGER) IS NULL OR g.id = %(gid)s)
              AND (%(state)s = 'all'
                   OR (%(state)s = 'closed') = (g.winning_number IS NOT NULL))
            GROUP BY g.id, l.name
            ORDER BY g.id DESC
        """, {"gid": game_id, "state": state})
        rows = cur.fetchall()

    games = []
    for r in rows:
        closed = r[4] is not None
        paid, pending, rejected = int(r[8]), int(r[9]), int(r[10])
        prizes = [int(v) for v in r[13:16] if v is not None]
        winning = [int(v) for v in (r[4], r[16], r[17]) if v is not None]
        # Los juegos cerrados cuando había un solo premio muestran solo ese
        single = len(prizes) == 1 and len(winning) <= 1
        labels = ["Premio"] if single else list(PLACES)
        shown = [(label, money(v)) for label, v in zip(labels, prizes)]
        extra = [
            *(shown or [("Premios", "-")]),
            ("Valor por número", money(r[5]) if r[5] else "-"),
            ("Reservas pagadas", str(paid)),
            ("Reservas pendientes de pago", str(pending)),
            ("Reservas rechazadas", str(rejected)),
            ("Total cobrado", money(int(r[11]))),
            ("Pendiente por cobrar", money(int(r[12]))),
        ]
        games.append({
            "id": int(r[0]),
            "mode": "Gold",
            "plan_header": "Pago",
            "digits": DIGITS,
            "lottery": r[1] or "",
            "date": r[2].strftime("%d/%m/%Y") if r[2] else "",
            "time": _time_12h(r[3]) if r[3] else "",
            "reserved": (paid + pending) * 5,
            # Cada jugador tiene una sola reserva vigente por juego
            "players": paid + pending,
            "winning_number": int(r[4]) if closed else None,
            "winning_numbers": winning,
            "prizes": prizes,
            "closed": closed,
            "open": False,  # Gold no usa los apartados temporales
            "status": "Cerrado" if closed else "Activo",
            "first_reserved_at": _colombia_time(r[6]),
            "last_reserved_at": _colombia_time(r[7]),
            "extra": extra,
            "prize_text": " · ".join(
                value if single else f"{place}.º {value}"
                for place, (_, value) in enumerate(shown, 1)) or "-",
        })
    return games


def add_gold_games(conn, games: List[Dict[str, Any]], state: str):
    """Los de Gold primero y luego los de cifras, para los reportes generales."""
    return list_gold_report_games(conn, state=state) + games


def any_detail(conn, game: Dict[str, Any]) -> Dict[str, Any]:
    load = gold_detail if game.get("mode") == "Gold" else game_detail
    return load(conn, game)


def _gold_players(conn, game: Dict[str, Any]) -> List[Dict[str, Any]]:
    with conn.cursor() as cur:
        cur.execute("""
            SELECT t.user_id, COALESCE(u.name, ''), CASE WHEN u.deleted_at IS NULL THEN COALESCE(u.phone, '') ELSE '' END,
                   COALESCE(u.public_code, ''), t.numbers, t.created_at,
                   t.status, t.amount, t.reviewed_at
            FROM public.gold_tickets t
            LEFT JOIN public.users u ON u.id = t.user_id
            WHERE t.game_id = %(gid)s
            ORDER BY t.created_at, t.id
        """, {"gid": game["id"]})
        rows = cur.fetchall()

    winning = game["winning_numbers"]
    players = []
    for r in rows:
        numbers = [int(n) for n in r[4]]
        payment = f"{STATUS_LABELS[r[6]]} · {money(int(r[7]))}"
        if r[8] is not None:
            payment += f" · revisado {_colombia_time(r[8])}"
        found = hits(numbers, winning, game["prizes"]) if r[6] == "approved" else []
        award = ""
        if found:
            award = "Ganó " + hits_text(found, len(winning))
            if len(found) > 1:
                award += f". Total: {money(hits_total(found))}"
        players.append({
            "user_id": r[0],
            "name": r[1] or "Sin nombre",
            "phone": r[2],
            "code": r[3],
            "numbers": numbers,
            "reserved_at": _colombia_time(r[5]),
            "plan": payment,
            "status": r[6],
            "won": bool(found),
            "award": award,
        })
    return players


def _winning_text(game: Dict[str, Any]) -> str:
    """«1.º 25 · 2.º 40 · 3.º 07»"""
    numbers = [fmt_number(n, DIGITS) for n in game["winning_numbers"]]
    if len(numbers) < 2:
        return "".join(numbers)
    return " · ".join(f"{place}.º {n}" for place, n in enumerate(numbers, 1))


def gold_detail(conn, game: Dict[str, Any]) -> Dict[str, Any]:
    everyone = _gold_players(conn, game)
    # Los rechazados no tienen números: solo se informan aparte
    players = [p for p in everyone if p["status"] != "rejected"]
    stats = round_stats(DIGITS, [n for p in players for n in p["numbers"]])
    return {
        "game": game,
        "players": players,
        "rejected": [p for p in everyone if p["status"] == "rejected"],
        "stats": stats,
        "holders": number_holders(players),
        "rounds": round_rows(stats, game["closed"]),
        "current": current_round_text(stats, game["closed"]),
        "winners": [p for p in players if p["won"]],
        "winning": _winning_text(game),
    }
