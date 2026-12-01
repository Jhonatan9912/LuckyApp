# app/services/admin/report_data.py
"""Datos comunes de los reportes de juegos: PDF y Excel muestran lo mismo."""
from collections import Counter
from datetime import datetime, timedelta, timezone
from typing import Any, Dict, List, Optional

COLOMBIA = timezone(timedelta(hours=-5))

# Un juego está cerrado cuando tiene número ganador; mientras no, sigue activo
STATES = ("active", "closed", "all")

# Al descargar varios juegos: "summary" (resumido) o "full" (detalle de cada uno)
DETAILS = ("summary", "full")

# Los números pendientes se listan si caben de forma legible
MAX_PENDING_LISTED = 1000

_PLANS = {
    "cm_prueba_2": "Prueba gratuita 2 cifras",
    "cm_prueba_3": "Prueba gratuita 3 cifras",
    "cm_prueba_4": "Prueba gratuita 4 cifras",
    "cm_prueba_5": "Prueba gratuita Quinta",
    "cms_suscripcion": "Starter 2 cifras",
    "cml_suscripcion": "Lite 3 cifras",
    "cm_suscripcion": "Completa 4 cifras",
    "cmu_suscripcion": "Quinta 5 cifras",
}


def fmt_number(number: int, digits: int) -> str:
    text = str(number).zfill(digits)
    return f"{text[:4]}-{text[4:]}" if digits == 5 else text


def thousands(value: int) -> str:
    return f"{value:,}".replace(",", ".")


def mode_label(digits: int) -> str:
    return "Quinta" if digits == 5 else f"{digits} cifras"


def game_mode(game: Dict[str, Any]) -> str:
    return game.get("mode") or mode_label(game["digits"])


def _time_12h(value) -> str:
    suffix = "a. m." if value.hour < 12 else "p. m."
    return f"{value.hour % 12 or 12}:{value.minute:02d} {suffix}"


def _aware(value):
    """Las fechas sin zona se guardan en UTC."""
    return value.replace(tzinfo=timezone.utc) if value.tzinfo is None else value


def _colombia_time(value) -> str:
    if value is None:
        return ""
    local = _aware(value).astimezone(COLOMBIA)
    return f"{local:%d/%m/%Y} {_time_12h(local)}"


def _plan_label(product_id, expires_at) -> str:
    if not product_id:
        return "Sin plan"
    key = str(product_id).split(":")[0]
    label = _PLANS.get(key, key)
    if expires_at is not None and _aware(expires_at) < datetime.now(timezone.utc):
        label += " (vencido)"
    return label


def now_text() -> str:
    """Fecha y hora de la consulta, en Colombia."""
    now = datetime.now(COLOMBIA)
    return f"{now:%d/%m/%Y} {_time_12h(now)}"


def list_report_games(
    conn, state: str = "active", game_id: Optional[int] = None
) -> List[Dict[str, Any]]:
    """Juegos con números reservados. Con game_id se ignora el estado."""
    if game_id is not None:
        state = "all"
    with conn.cursor() as cur:
        cur.execute("""
            SELECT g.id,
                   COALESCE(g.digits, 3),
                   COALESCE(l.name, g.lottery_name, ''),
                   g.scheduled_date,
                   g.scheduled_time,
                   COUNT(gn.id),
                   COUNT(DISTINCT gn.taken_by),
                   g.winning_number,
                   g.state_id,
                   COUNT(DISTINCT gn.taken_by)
                       FILTER (WHERE gn.number = g.winning_number),
                   MIN(gn.taken_at),
                   MAX(gn.taken_at)
            FROM public.games g
            JOIN public.game_numbers gn ON gn.game_id = g.id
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
        closed = r[7] is not None
        if closed:
            status = "Cerrado"
        elif r[8] == 2:
            status = "Lleno, esperando sorteo"
        else:
            status = "Activo"
        games.append({
            "id": int(r[0]),
            "digits": int(r[1]),
            "lottery": r[2] or "",
            "date": r[3].strftime("%d/%m/%Y") if r[3] else "",
            "time": _time_12h(r[4]) if r[4] else "",
            "reserved": int(r[5]),
            "players": int(r[6]),
            "winning_number": int(r[7]) if closed else None,
            "closed": closed,
            "open": not closed and r[8] != 2,
            "status": status,
            "winners": int(r[9]),
            "first_reserved_at": _colombia_time(r[10]),
            "last_reserved_at": _colombia_time(r[11]),
        })
    return games


def game_players(conn, game: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Una fila por jugador, en el orden en que reservaron."""
    with conn.cursor() as cur:
        cur.execute("""
            SELECT gn.taken_by,
                   COALESCE(u.name, ''),
                   CASE WHEN u.deleted_at IS NULL THEN COALESCE(u.phone, '') ELSE '' END,
                   COALESCE(u.public_code, ''),
                   ARRAY_AGG(gn.number ORDER BY gn.position),
                   MIN(gn.taken_at),
                   s.last_product_id,
                   s.expires_at
            FROM public.game_numbers gn
            LEFT JOIN public.users u ON u.id = gn.taken_by
            LEFT JOIN public.user_subscriptions s
                   ON s.user_id = gn.taken_by AND s.entitlement = 'pro'
            WHERE gn.game_id = %(gid)s
            GROUP BY gn.taken_by, u.name, u.phone, u.deleted_at, u.public_code,
                     s.last_product_id, s.expires_at
            ORDER BY MIN(gn.taken_at), gn.taken_by
        """, {"gid": game["id"]})
        rows = cur.fetchall()

    winning = game["winning_number"]
    players = []
    for r in rows:
        numbers = [int(n) for n in r[4]]
        players.append({
            "user_id": r[0],
            "name": r[1] or "Sin nombre",
            "phone": r[2],
            "code": r[3],
            "numbers": numbers,
            "reserved_at": _colombia_time(r[5]),
            "plan": _plan_label(r[6], r[7]),
            "won": winning is not None and winning in numbers,
        })
    return players


def number_holders(players: List[Dict[str, Any]]) -> List[tuple]:
    """
    [(número, [jugadores en orden de reserva])] de todos los números reservados.
    `players` ya viene en orden de reserva.
    """
    holders: Dict[int, List[Dict[str, Any]]] = {}
    for player in players:
        for number in player["numbers"]:
            holders.setdefault(number, []).append(player)
    return [(n, holders[n]) for n in sorted(holders)]


def game_name(game: Dict[str, Any]) -> str:
    return "Gold" if game.get("mode") == "Gold" else "Juego"


def is_winning(game: Dict[str, Any], number: int) -> bool:
    """Gold tiene 3 números ganadores; los demás juegos, uno."""
    if "winning_numbers" in game:
        return number in game["winning_numbers"]
    return number == game["winning_number"]


def winning_title(game: Dict[str, Any]) -> str:
    return ("Números ganadores" if len(game.get("winning_numbers") or []) > 1
            else "Número ganador")


def holder_label(player: Dict[str, Any]) -> str:
    """El código distingue a jugadores con el mismo nombre."""
    return f"{player['name']} ({player['code']})" if player["code"] else player["name"]


def round_stats(digits: int, numbers: List[int]) -> Dict[str, Any]:
    """Estado del reparto por vueltas a partir de los números reservados."""
    capacity = 10 ** digits
    uses = Counter(n for n in numbers if 0 <= n < capacity)
    rounds_done = min(uses.values()) if len(uses) == capacity else 0
    pending = [n for n in range(capacity) if uses.get(n, 0) == rounds_done]
    return {
        "capacity": capacity,
        "uses": uses,
        "rounds_done": rounds_done,
        "pending": pending,
        "given_in_round": capacity - len(pending),
        "repeated": sum(1 for times in uses.values() if times > 1),
        "max_times": max(uses.values(), default=0),
        # Salieron otra vez sin que todos hubieran salido: debería ser 0
        "ahead": sum(1 for c in uses.values() if c > rounds_done + 1),
        "out_of_range": sum(1 for n in numbers if n < 0 or n >= capacity),
    }


def round_rows(stats: Dict[str, Any], closed: bool) -> List[Dict[str, Any]]:
    """Vuelta por vuelta: cuántos números salieron y cuántos faltan."""
    capacity = stats["capacity"]
    last = max(stats["max_times"],
               stats["rounds_done"] + (1 if stats["given_in_round"] else 0))
    rows = []
    for number in range(1, last + 1):
        given = sum(1 for times in stats["uses"].values() if times >= number)
        if given == capacity:
            status = "Completa"
        else:
            status = "Incompleta al cerrar" if closed else "En curso"
        rows.append({"round": number, "given": given,
                     "missing": capacity - given, "status": status})
    return rows


def current_round_text(stats: Dict[str, Any], closed: bool) -> str:
    """La vuelta del juego dicha en palabras."""
    done, given = stats["rounds_done"], stats["given_in_round"]
    if done and not given:
        return (f"Cerró al terminar la vuelta {done}" if closed else
                f"Terminó la vuelta {done}; la {done + 1} aún no empieza")
    verb = "Cerró en" if closed else "Va en"
    return (f"{verb} la vuelta {done + 1}: "
            f"{'salieron' if closed else 'han salido'} "
            f"{thousands(given)} de {thousands(stats['capacity'])} números")


def pending_title(stats: Dict[str, Any], closed: bool) -> str:
    number = stats["rounds_done"] + 1
    verb = "Números que no salieron en" if closed else "Pendientes en"
    return f"{verb} la vuelta {number} ({thousands(len(stats['pending']))})"


def game_detail(conn, game: Dict[str, Any]) -> Dict[str, Any]:
    """Todo lo que se necesita para reportar un juego."""
    players = game_players(conn, game)
    stats = round_stats(game["digits"], [n for p in players for n in p["numbers"]])
    return {
        "game": game,
        "players": players,
        "stats": stats,
        "holders": number_holders(players),
        "rounds": round_rows(stats, game["closed"]),
        "current": current_round_text(stats, game["closed"]),
        "winners": [p for p in players if p["won"]],
        "winning": (fmt_number(game["winning_number"], game["digits"])
                    if game["closed"] else ""),
    }


def winners_text(detail: Dict[str, Any]) -> str:
    if not detail["game"]["closed"]:
        return ""
    return ", ".join(
        holder_label(p) + (f" - {p['award']}" if p.get("award") else "")
        for p in detail["winners"]) or "Nadie"
