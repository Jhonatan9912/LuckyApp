# app/services/gold/gold_service.py
"""
Juego Gold: el jugador escoge a mano 5 números del 00 al 99 y los paga por fuera.

- Cada reserva queda "pendiente" hasta que el administrador la aprueba (pagó) o
  la rechaza (no pagó; sus números vuelven a estar disponibles).
- Mismas vueltas que los demás juegos: un número solo se repite cuando ya
  salieron los 100. El juego solo se cierra al publicar el ganador.
- El precio y los premios quedan fijos en cada juego desde su primera reserva.
- El administrador da 1, 2 o 3 premios. Cada uno tiene su número ganador y se
  publican juntos (pueden repetirse).
  Un jugador recibe todos los que acierte; si varios tienen el número, cada uno
  recibe el premio completo.

- Si quien paga fue referido, al aprobar la reserva quien lo invitó gana la
  comisión fija que configure el administrador. Entra al mismo libro de
  comisiones de las suscripciones (retenida, disponible, retiro).

Usa tablas propias: no comparte nada con los juegos de 2 a 5 cifras.
"""
import logging
import threading
from collections import Counter
from datetime import datetime
from typing import Any, Dict, List, Optional

from flask import current_app
from sqlalchemy import text

from app.db.database import db
from app.security.guards import is_admin
from app.services.admin.games_service import time_text
from app.services.games import modes_service
from app.services.games.rounds import numbers_out_of_turn
from app.services.referrals import balance_service as balance

log = logging.getLogger("gold")

DIGITS = 2
CAPACITY = 100
PICKS = 5
MAX_PRICE = 10_000_000
MAX_PRIZE = 100_000_000_000
PLACES = ("1.er premio", "2.º premio", "3.er premio")
PRIZE_KEYS = ("prize", "prize2", "prize3")
WINNING_KEYS = ("winning_number", "winning_number2", "winning_number3")
METHODS = ("bank", "wallet", "key")
ACCOUNT_TYPES = ("ahorros", "corriente")
STATUS_LABELS = {
    "pending": "Pendiente de pago",
    "approved": "Reservado",
    "rejected": "Rechazado",
}

_SCHEMA = [
    """
    CREATE TABLE IF NOT EXISTS gold_settings (
        id               SMALLINT PRIMARY KEY CHECK (id = 1),
        price_per_number INTEGER NOT NULL CHECK (price_per_number > 0),
        method_type      TEXT NOT NULL,
        bank_name        TEXT NOT NULL DEFAULT '',
        account_type     TEXT NOT NULL DEFAULT '',
        wallet_name      TEXT NOT NULL DEFAULT '',
        account_number   TEXT NOT NULL,
        holder_name      TEXT NOT NULL,
        updated_by       INTEGER,
        updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS gold_games (
        id               SERIAL PRIMARY KEY,
        lottery_id       INTEGER,
        lottery_name     TEXT,
        scheduled_date   DATE,
        scheduled_time   TIME,
        winning_number   SMALLINT,
        price_per_number INTEGER,
        created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
        closed_at        TIMESTAMPTZ
    )
    """,
    # Un solo juego Gold abierto a la vez
    """
    CREATE UNIQUE INDEX IF NOT EXISTS uq_gold_one_open_game
        ON gold_games ((TRUE)) WHERE winning_number IS NULL
    """,
    # Premio en pesos. Se agrega aparte porque las tablas ya existen en producción
    "ALTER TABLE gold_settings ADD COLUMN IF NOT EXISTS prize BIGINT",
    "ALTER TABLE gold_games ADD COLUMN IF NOT EXISTS prize BIGINT",
    # 2.º y 3.er premio. "prize" y "winning_number" son los del 1.º; los juegos
    # cerrados antes de esto se quedan con un solo premio
    "ALTER TABLE gold_settings ADD COLUMN IF NOT EXISTS prize2 BIGINT",
    "ALTER TABLE gold_settings ADD COLUMN IF NOT EXISTS prize3 BIGINT",
    "ALTER TABLE gold_games ADD COLUMN IF NOT EXISTS prize2 BIGINT",
    "ALTER TABLE gold_games ADD COLUMN IF NOT EXISTS prize3 BIGINT",
    "ALTER TABLE gold_games ADD COLUMN IF NOT EXISTS winning_number2 SMALLINT",
    "ALTER TABLE gold_games ADD COLUMN IF NOT EXISTS winning_number3 SMALLINT",
    # Pesos que gana quien refirió, por cada reserva pagada. Vacío: no hay comisión
    "ALTER TABLE gold_settings ADD COLUMN IF NOT EXISTS referral_commission BIGINT",
    """
    CREATE TABLE IF NOT EXISTS gold_tickets (
        id          SERIAL PRIMARY KEY,
        game_id     INTEGER NOT NULL REFERENCES gold_games(id),
        user_id     INTEGER NOT NULL REFERENCES users(id),
        numbers     INTEGER[] NOT NULL,
        status      TEXT NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending', 'approved', 'rejected')),
        amount      INTEGER NOT NULL,
        created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
        reviewed_at TIMESTAMPTZ,
        reviewed_by INTEGER
    )
    """,
    # 5 números por jugador en cada juego (los rechazados no cuentan)
    """
    CREATE UNIQUE INDEX IF NOT EXISTS uq_gold_ticket_per_player
        ON gold_tickets (game_id, user_id) WHERE status <> 'rejected'
    """,
    "ALTER TABLE gold_tickets "
    "ADD COLUMN IF NOT EXISTS paid_with_balance BOOLEAN NOT NULL DEFAULT FALSE",
]

# La hora del sorteo se guarda en hora de Colombia
_SQL_DRAW_PASSED = """
    COALESCE(
        scheduled_date + COALESCE(scheduled_time, TIME '23:59:59')
            <= (NOW() AT TIME ZONE 'America/Bogota'),
        FALSE)
"""


class GoldError(Exception):
    def __init__(self, code: str, message: str, status: int = 400):
        super().__init__(message)
        self.code, self.message, self.status = code, message, status


def ensure_gold_tables(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                conn.execute(text("SELECT pg_advisory_xact_lock(7300, 1)"))
                for statement in _SCHEMA:
                    conn.execute(text(statement))
        except Exception:
            app.logger.exception("ensure_gold_tables failed")


def _lock() -> None:
    """Un solo cambio de Gold a la vez; se libera al terminar la transacción."""
    db.session.execute(text("SELECT pg_advisory_xact_lock(7302, 0)"))


def _one(sql: str, **params):
    row = db.session.execute(text(sql), params).mappings().first()
    return dict(row) if row else None


def _all(sql: str, **params) -> List[dict]:
    return [dict(r) for r in db.session.execute(text(sql), params).mappings()]


def fmt(number: int) -> str:
    return f"{number:02d}"


def money(value: int) -> str:
    return "$" + f"{value:,}".replace(",", ".")


# ───────────────────────── Premios ─────────────────────────

def winning_list(row: dict) -> List[int]:
    """Números ganadores en orden de premio; vacía si no se han publicado."""
    return [int(row[k]) for k in WINNING_KEYS if row.get(k) is not None]


def prize_list(row: dict) -> List[int]:
    return [int(row[k]) for k in PRIZE_KEYS if row.get(k) is not None]


def hits(numbers, winning: List[int], prizes: List[int]) -> List[Dict[str, Any]]:
    """Los premios que se gana una reserva pagada con esos números."""
    return [{"place": place, "number": number,
             "prize": prizes[place - 1] if place <= len(prizes) else None}
            for place, number in enumerate(winning, 1) if number in numbers]


def hits_total(found: List[dict]) -> int:
    return sum(h["prize"] or 0 for h in found)


def hits_text(found: List[dict], total_places: int) -> str:
    """«1.er premio con el 25 ($300.000) y 3.er premio con el 07 ($50.000)»"""
    parts = []
    for h in found:
        label = PLACES[h["place"] - 1] if total_places > 1 else "Premio"
        value = f" ({money(h['prize'])})" if h["prize"] else ""
        parts.append(f"{label} con el {fmt(h['number'])}{value}")
    return " y ".join([", ".join(parts[:-1]), parts[-1]] if len(parts) > 2 else parts)


def _outcome(row: dict, status: str, numbers) -> Dict[str, Any]:
    winning = winning_list(row)
    found = hits(numbers, winning, prize_list(row)) if status == "approved" else []
    return {"winning_numbers": winning, "won": bool(found), "hits": found,
            "won_total": hits_total(found)}


# ───────────────────────── Datos de pago ─────────────────────────

def get_settings() -> Optional[Dict[str, Any]]:
    row = _one("SELECT * FROM gold_settings WHERE id = 1")
    if row:
        row.pop("updated_at", None)
        row.pop("updated_by", None)
        row.pop("id", None)
    return row


def _clean(data: dict, key: str, label: str, limit: int = 60) -> str:
    value = " ".join(str(data.get(key) or "").split())
    if not value:
        raise GoldError("INVALID", f"Falta: {label}.")
    if len(value) > limit:
        raise GoldError("INVALID", f"{label}: máximo {limit} caracteres.")
    return value


def save_settings(data: dict, admin_id: int) -> Dict[str, Any]:
    try:
        price = int(data.get("price_per_number"))
    except (TypeError, ValueError):
        raise GoldError("INVALID", "El valor por número debe ser un número entero.")
    if not 0 < price <= MAX_PRICE:
        raise GoldError("INVALID", f"El valor por número va de $1 a {money(MAX_PRICE)}.")

    prizes = []
    for position, (key, label) in enumerate(zip(PRIZE_KEYS, PLACES)):
        raw = data.get(key)
        # El 2.º y el 3.º son opcionales: sin valor, no se dan
        if position and raw in (None, ""):
            prizes.append(None)
            continue
        try:
            value = int(raw)
        except (TypeError, ValueError):
            raise GoldError("INVALID", f"Escribe el valor del {label}.")
        if not 0 < value <= MAX_PRIZE:
            raise GoldError("INVALID", f"El {label} va de $1 a {money(MAX_PRIZE)}.")
        if prizes and prizes[-1] is None:
            raise GoldError("INVALID", "Para dar el 3.er premio primero escribe el 2.º.")
        prizes.append(value)

    if "referral_commission" in data:
        raw = data.get("referral_commission")
        if raw in (None, "", 0):
            commission = None
        elif type(raw) is not int or not 0 < raw <= MAX_PRICE:
            raise GoldError("INVALID", "La comisión por referido va de $1 a "
                            f"{money(MAX_PRICE)}, o déjala vacía.")
        else:
            commission = raw
    else:
        # Las versiones anteriores no la envían: no se borra
        commission = (get_settings() or {}).get("referral_commission")

    if commission and commission >= price * PICKS:
        raise GoldError("INVALID", "La comisión por referido debe ser menor que lo "
                        f"que paga el jugador ({money(price * PICKS)}).")

    method = data.get("method_type")
    if method not in METHODS:
        raise GoldError("INVALID", "Elige el tipo de cuenta.")

    values = {"price": price, **dict(zip(PRIZE_KEYS, prizes)), "method": method,
              "commission": commission,
              "bank": "", "atype": "", "wallet": "", "uid": admin_id}
    if method == "bank":
        values["bank"] = _clean(data, "bank_name", "Banco")
        values["atype"] = data.get("account_type")
        if values["atype"] not in ACCOUNT_TYPES:
            raise GoldError("INVALID", "Elige si la cuenta es de ahorros o corriente.")
        number_label = "Número de cuenta"
    elif method == "wallet":
        values["wallet"] = _clean(data, "wallet_name", "Billetera")
        number_label = "Número de celular"
    else:
        number_label = "Llave"
    values["number"] = _clean(data, "account_number", number_label)
    values["holder"] = _clean(data, "holder_name", "Nombre del titular", 80)

    _lock()
    db.session.execute(text("""
        INSERT INTO gold_settings (id, price_per_number, prize, prize2, prize3,
            method_type, bank_name, account_type, wallet_name, account_number,
            holder_name, referral_commission, updated_by)
        VALUES (1, :price, :prize, :prize2, :prize3, :method, :bank, :atype, :wallet,
            :number, :holder, :commission, :uid)
        ON CONFLICT (id) DO UPDATE SET
            price_per_number = :price, prize = :prize, prize2 = :prize2,
            prize3 = :prize3, method_type = :method,
            bank_name = :bank,
            account_type = :atype, wallet_name = :wallet, account_number = :number,
            holder_name = :holder, referral_commission = :commission,
            updated_by = :uid, updated_at = NOW()
    """), values)
    db.session.commit()
    return get_settings()


def payment_info(settings: Optional[dict]) -> Optional[Dict[str, Any]]:
    """A dónde debe consignar el jugador, listo para mostrar."""
    if not settings:
        return None
    method = settings["method_type"]
    if method == "bank":
        title = f"Cuenta de {settings['account_type']} · {settings['bank_name']}"
        label = "Número de cuenta"
    elif method == "wallet":
        title, label = settings["wallet_name"], "Número de celular"
    else:
        title, label = "Llave", "Llave"
    return {"title": title, "label": label, "number": settings["account_number"],
            "holder": settings["holder_name"]}


# ───────────────────────── Juego abierto ─────────────────────────

def _game_row(game_id: int) -> Optional[dict]:
    return _one(f"""
        SELECT g.id, g.lottery_id, COALESCE(l.name, g.lottery_name, '') AS lottery,
               g.scheduled_date, g.scheduled_time, g.winning_number,
               g.winning_number2, g.winning_number3, g.price_per_number, g.prize,
               g.prize2, g.prize3, {_SQL_DRAW_PASSED} AS draw_passed
        FROM gold_games g
        LEFT JOIN lotteries l ON l.id = g.lottery_id
        WHERE g.id = :gid
    """, gid=game_id)


def _open_game_id() -> int:
    """El juego abierto; lo crea si no hay. Requiere _lock()."""
    gid = db.session.execute(text(
        "SELECT id FROM gold_games WHERE winning_number IS NULL"
    )).scalar()
    if gid is None:
        gid = db.session.execute(text(
            "INSERT INTO gold_games DEFAULT VALUES RETURNING id"
        )).scalar()
    return int(gid)


def _uses(game_id: int) -> Counter:
    """Cuántas veces está tomado cada número (pendientes y reservados)."""
    rows = db.session.execute(text("""
        SELECT n, COUNT(*)
        FROM gold_tickets t, unnest(t.numbers) AS n
        WHERE t.game_id = :gid AND t.status <> 'rejected'
        GROUP BY n
    """), {"gid": game_id}).fetchall()
    return Counter({int(n): int(c) for n, c in rows})


def board(uses) -> Dict[str, Any]:
    """
    Números que se pueden escoger ahora: los más atrasados de la vuelta.
    Si quedan menos de 5, esos son obligatorios y el resto sale de la siguiente.
    """
    levels = sorted({uses.get(n, 0) for n in range(CAPACITY)})
    current = levels[0]
    lowest = [n for n in range(CAPACITY) if uses.get(n, 0) == current]
    available, required = list(lowest), []
    if len(lowest) < PICKS:
        required = list(lowest)
        for level in levels[1:]:
            available += [n for n in range(CAPACITY) if uses.get(n, 0) == level]
            if len(available) >= PICKS:
                break
    return {"available": sorted(available), "required": required,
            "round": current + 1, "left_in_round": len(lowest)}


def _fixed_for(game: dict, settings: dict, key: str) -> int:
    """
    Valor por número del juego ("price_per_number"): queda fijo mientras alguien
    tenga una reserva vigente.
    """
    if game[key] and _taken(game["id"]):
        return int(game[key])
    return int(settings[key])


def _ready(settings: Optional[dict]) -> bool:
    """Para jugar hacen falta los datos de pago y al menos el primer premio."""
    return bool(settings and settings.get("prize"))


def _taken(game_id: int) -> bool:
    return db.session.execute(text("""
        SELECT 1 FROM gold_tickets
        WHERE game_id = :gid AND status <> 'rejected' LIMIT 1
    """), {"gid": game_id}).first() is not None


def _fixed_prizes(game: dict, settings: Optional[dict]) -> List[int]:
    """
    Con reservas vigentes, el juego conserva cuántos premios son y su valor;
    sin reservas, rige lo que esté configurado.
    """
    if game["prize"] and _taken(game["id"]):
        return prize_list(game)
    return prize_list(settings or {})


def _schedule(game: dict) -> Dict[str, str]:
    return {
        "lottery": game["lottery"],
        "date": game["scheduled_date"].isoformat() if game["scheduled_date"] else "",
        "time": game["scheduled_time"].strftime("%H:%M") if game["scheduled_time"] else "",
    }


def _ticket_json(row: dict) -> Dict[str, Any]:
    return {
        "id": row["id"],
        "game_id": row["game_id"],
        "numbers": [int(n) for n in row["numbers"]],
        "status": row["status"],
        "status_label": STATUS_LABELS[row["status"]],
        "amount": int(row["amount"]),
        "paid_with_balance": bool(row.get("paid_with_balance")),
        "created_at": row["created_at"].isoformat() if row["created_at"] else "",
    }


# ───────────────────────── Jugador ─────────────────────────

def player_state(user_id: int) -> Dict[str, Any]:
    settings = get_settings()
    if not _ready(settings):
        return {"configured": False, "history": player_history(user_id)}

    _lock()
    game = _game_row(_open_game_id())
    mine = _one("""
        SELECT * FROM gold_tickets
        WHERE game_id = :gid AND user_id = :uid ORDER BY id DESC LIMIT 1
    """, gid=game["id"], uid=user_id)
    price = _fixed_for(game, settings, "price_per_number")
    prizes = _fixed_prizes(game, settings)
    blocked = modes_service.closed_message("gold")
    state = {
        "configured": True,
        "game": {"id": game["id"], **_schedule(game),
                 "accepting": not game["draw_passed"] and not blocked},
        "mode_closed": blocked,
        "price_per_number": price,
        "total": price * PICKS,
        "prize": prizes[0],
        "prizes": prizes,
        "payment": payment_info(settings),
        "board": board(_uses(game["id"])),
        "ticket": _ticket_json(mine) if mine else None,
        # La reserva del administrador entra aprobada: no se le pide consignar
        "auto_approved": is_admin(user_id),
    }
    db.session.commit()
    balance.refresh()
    state["balance"] = 0 if is_admin(user_id) else balance.available_cop(user_id)
    state["history"] = player_history(user_id)
    return state


def player_history(user_id: int) -> List[Dict[str, Any]]:
    rows = _all("""
        SELECT t.*, g.winning_number, g.winning_number2, g.winning_number3,
               g.prize, g.prize2, g.prize3,
               COALESCE(l.name, g.lottery_name, '') AS lottery,
               g.scheduled_date, g.scheduled_time
        FROM gold_tickets t
        JOIN gold_games g ON g.id = t.game_id
        LEFT JOIN lotteries l ON l.id = g.lottery_id
        WHERE t.user_id = :uid
        ORDER BY t.id DESC LIMIT 50
    """, uid=user_id)
    items = []
    for r in rows:
        item = _ticket_json(r)
        item.update(_schedule(r))
        item["winning_number"] = r["winning_number"]
        item["prize"] = r["prize"]
        item["prizes"] = prize_list(r)
        item.update(_outcome(r, r["status"], item["numbers"]))
        items.append(item)
    return items


def reserve(
    user_id: int, numbers: Any, expected_total: Any, expected_prize: Any = None,
    expected_prizes: Any = None, approved_by: Optional[int] = None,
    use_balance: bool = False,
) -> Dict[str, Any]:
    if (not isinstance(numbers, list) or len(numbers) != PICKS
            or any(type(n) is not int or not 0 <= n < CAPACITY for n in numbers)
            or len(set(numbers)) != PICKS):
        raise GoldError("INVALID", f"Debes escoger exactamente {PICKS} números distintos.")

    _lock()
    blocked = modes_service.closed_message("gold")
    if blocked:
        raise GoldError("MODE_CLOSED", blocked, 409)
    settings = get_settings()
    if not _ready(settings):
        raise GoldError("NOT_CONFIGURED", "Gold todavía no está disponible.", 409)
    game = _game_row(_open_game_id())
    if game["draw_passed"]:
        raise GoldError("CLOSED", "Las reservas de este juego ya cerraron porque llegó "
                        "la hora del sorteo.", 409)

    already = db.session.execute(text("""
        SELECT 1 FROM gold_tickets
        WHERE game_id = :gid AND user_id = :uid AND status <> 'rejected'
    """), {"gid": game["id"], "uid": user_id}).first()
    if already:
        raise GoldError("ALREADY_RESERVED", "Ya tienes 5 números en este juego. Podrás "
                        "volver a jugar cuando se anuncie el ganador.", 409)

    if numbers_out_of_turn(CAPACITY, _uses(game["id"]), numbers):
        raise GoldError("UNAVAILABLE", "Alguno de esos números ya no está disponible. "
                        "Escoge de nuevo.", 409)
    uses = _uses(game["id"])
    required = board(uses)["required"]
    if not set(required).issubset(numbers):
        raise GoldError("UNAVAILABLE", "Tu selección debe incluir los números que faltan "
                        "para completar la vuelta.", 409)

    price = _fixed_for(game, settings, "price_per_number")
    prizes = _fixed_prizes(game, settings)
    # Las versiones anteriores de la app solo envían el primer premio
    if (expected_total != price * PICKS or expected_prize not in (None, prizes[0])
            or expected_prizes not in (None, prizes)):
        raise GoldError("PRICE_CHANGED", "El valor o los premios cambiaron. Revísalos "
                        "antes de reservar.", 409)

    _fix_values(game["id"], price, prizes)
    row = _one("""
        INSERT INTO gold_tickets (game_id, user_id, numbers, amount)
        VALUES (:gid, :uid, :numbers, :amount)
        RETURNING *
    """, gid=game["id"], uid=user_id, numbers=list(numbers), amount=price * PICKS)
    # La del administrador, o la que él registra como ya pagada por un cliente,
    # queda aprobada de una vez, sin comisión de referido
    if approved_by is None and is_admin(user_id):
        approved_by = user_id
    if approved_by is not None:
        row = _one("""
            UPDATE gold_tickets
            SET status = 'approved', reviewed_at = NOW(), reviewed_by = :uid
            WHERE id = :id
            RETURNING *
        """, uid=approved_by, id=row["id"])
    elif use_balance:
        # La plata ya está en el sistema: se descuenta y queda aprobada, con la
        # misma comisión de referido que cualquier reserva pagada
        try:
            balance.spend(user_id, int(row["amount"]))
        except balance.BalanceError as e:
            db.session.rollback()
            raise GoldError(e.code, e.message, e.status)
        row = _one("""
            UPDATE gold_tickets
            SET status = 'approved', reviewed_at = NOW(), paid_with_balance = TRUE
            WHERE id = :id
            RETURNING *
        """, id=row["id"])
        _referral_commission(row)
    db.session.commit()
    return {"ticket": _ticket_json(row), "payment": payment_info(settings)}


def _fix_values(game_id: int, price: int, prizes: List[int]) -> None:
    db.session.execute(text("""
        UPDATE gold_games
        SET price_per_number = :p, prize = :a, prize2 = :b, prize3 = :c
        WHERE id = :gid
    """), {"p": price, **dict(zip("abc", prizes + [None] * (3 - len(prizes)))),
           "gid": game_id})


# ───────────────────────── Avisos ─────────────────────────

def _notify(user_ids: List[int], title: str, body: str, kind: str, game_id: int) -> list:
    """Guarda el aviso en la app; devuelve el push que se envía tras el commit."""
    if not user_ids:
        return []
    for uid in user_ids:
        db.session.execute(text("""
            INSERT INTO notifications (user_id, title, body, data)
            VALUES (:uid, :title, :body,
                    jsonb_build_object('type', CAST(:kind AS TEXT),
                                       'gold_game_id', CAST(:gid AS INTEGER)))
        """), {"uid": uid, "title": title, "body": body, "kind": kind, "gid": game_id})
    try:
        with db.session.begin_nested():
            tokens = db.session.execute(text("""
                SELECT device_token FROM device_tokens
                WHERE user_id = ANY(:uids) AND COALESCE(revoked, FALSE) = FALSE
            """), {"uids": list(user_ids)}).scalars().all()
    except Exception:
        log.exception("gold push tokens lookup failed")
        return []
    return [(list(tokens), title, body, {"type": kind, "gold_game_id": str(game_id)})] \
        if tokens else []


def _send_pushes(pushes: list) -> None:
    if not pushes:
        return
    from app.services.notify.push_sender import send_bulk_push
    app = current_app._get_current_object()

    def _send():
        with app.app_context():
            for tokens, title, body, data in pushes:
                try:
                    send_bulk_push(tokens, title, body, data=data)
                except Exception:
                    app.logger.exception("gold push failed")

    threading.Thread(target=_send, daemon=True).start()


# ───────────────────────── Administrador ─────────────────────────

def admin_games() -> List[Dict[str, Any]]:
    _lock()
    _open_game_id()  # siempre hay un juego para programar
    db.session.commit()
    rows = _all("""
        SELECT g.id, g.lottery_id, COALESCE(l.name, g.lottery_name, '') AS lottery,
               g.scheduled_date, g.scheduled_time, g.winning_number,
               g.winning_number2, g.winning_number3,
               g.price_per_number, g.prize, g.prize2, g.prize3,
               COALESCE(
                   g.scheduled_date + COALESCE(g.scheduled_time, TIME '23:59:59')
                       <= (NOW() AT TIME ZONE 'America/Bogota'), FALSE) AS draw_passed,
               COUNT(t.id) FILTER (WHERE t.status = 'pending')  AS pending,
               COUNT(t.id) FILTER (WHERE t.status = 'approved') AS approved,
               COUNT(t.id) FILTER (WHERE t.status = 'rejected') AS rejected,
               COALESCE(SUM(t.amount) FILTER (WHERE t.status = 'approved'), 0) AS collected,
               COALESCE(SUM(t.amount) FILTER (WHERE t.status = 'pending'), 0)  AS to_collect,
               COUNT(t.id) FILTER (WHERE t.status = 'approved' AND (
                   g.winning_number = ANY(t.numbers)
                   OR g.winning_number2 = ANY(t.numbers)
                   OR g.winning_number3 = ANY(t.numbers)))                     AS winners
        FROM gold_games g
        LEFT JOIN lotteries l ON l.id = g.lottery_id
        LEFT JOIN gold_tickets t ON t.game_id = g.id
        GROUP BY g.id, l.name
        ORDER BY g.id DESC
        LIMIT 200
    """)
    settings = get_settings()
    ready = _ready(settings)

    def prizes_of(r: dict) -> List[int]:
        if r["winning_number"] is None and not (r["pending"] or r["approved"]):
            return prize_list(settings or {})
        return prize_list(r)

    return [{
        "id": r["id"], "lottery_id": r["lottery_id"], **_schedule(r),
        # Sale en las listas generales: el abierto, si ya se puede jugar
        "listed": bool(r["winning_number"] is not None or r["pending"]
                       or r["approved"] or ready),
        "winning_number": r["winning_number"],
        "winning_numbers": winning_list(r),
        "closed": r["winning_number"] is not None,
        "draw_passed": bool(r["draw_passed"]),
        "price_per_number": r["price_per_number"],
        "prize": r["prize"],
        "prizes": prizes_of(r),
        **{k: int(r[k]) for k in
           ("pending", "approved", "rejected", "collected", "to_collect", "winners")},
    } for r in rows]


def admin_tickets(game_id: int) -> List[Dict[str, Any]]:
    rows = _all("""
        SELECT t.*, u.name, u.public_code, g.winning_number, g.winning_number2,
               g.winning_number3, g.prize, g.prize2, g.prize3,
               CASE WHEN u.deleted_at IS NULL THEN u.phone END AS phone
        FROM gold_tickets t
        JOIN gold_games g ON g.id = t.game_id
        LEFT JOIN users u ON u.id = t.user_id
        WHERE t.game_id = :gid
        ORDER BY (t.status <> 'pending'), t.created_at, t.id
    """, gid=game_id)
    commission = (get_settings() or {}).get("referral_commission")

    def referral_of(r: dict) -> Optional[Dict[str, Any]]:
        """Quién ganaría comisión si se aprueba esta reserva."""
        if not commission or r["status"] != "pending":
            return None
        referrer = _referrer_of(r["user_id"])
        if referrer is None:
            return None
        name = db.session.execute(text("SELECT name FROM users WHERE id = :id"),
                                  {"id": referrer}).scalar()
        return {"name": name or "Sin nombre", "amount": int(commission)}

    return [{
        **_ticket_json(r),
        "referral_preview": referral_of(r),
        "name": r["name"] or "Sin nombre",
        "phone": r["phone"] or "",
        "code": r["public_code"] or "",
        **_outcome(r, r["status"], r["numbers"]),
    } for r in rows]


def admin_participations(state: str = "active") -> List[Dict[str, Any]]:
    """
    Una fila por reserva vigente (pagada o pendiente), para la lista general de
    Jugadores. state: "active" (juegos sin ganador) o "historical".
    """
    closed = state == "historical"
    rows = _all(f"""
        SELECT t.game_id, t.user_id, t.numbers, t.status, u.name, u.public_code,
               COALESCE(l.name, g.lottery_name, '') AS lottery,
               (t.created_at AT TIME ZONE 'America/Bogota') AS reserved_at
        FROM gold_tickets t
        JOIN gold_games g ON g.id = t.game_id
        LEFT JOIN lotteries l ON l.id = g.lottery_id
        LEFT JOIN users u ON u.id = t.user_id
        WHERE t.status <> 'rejected'
          AND g.winning_number IS {"NOT NULL" if closed else "NULL"}
        ORDER BY t.game_id DESC, t.created_at, t.id
    """)
    return [{
        "game_id": r["game_id"], "user_id": r["user_id"],
        "player_name": r["name"] or "Sin nombre", "code": r["public_code"] or "",
        "lottery_name": r["lottery"],
        "played_date": r["reserved_at"].strftime("%Y-%m-%d"),
        "played_time": r["reserved_at"].strftime("%H:%M"),
        "numbers": [int(n) for n in r["numbers"]],
        "status": r["status"], "status_label": STATUS_LABELS[r["status"]],
    } for r in rows]


def open_games_count() -> int:
    """El juego Gold abierto cuenta si ya se puede jugar o tiene reservas."""
    ready = _ready(get_settings())
    return int(db.session.execute(text("""
        SELECT COUNT(*) FROM gold_games g
        WHERE g.winning_number IS NULL
          AND (:ready OR EXISTS (SELECT 1 FROM gold_tickets t
               WHERE t.game_id = g.id AND t.status <> 'rejected'))
    """), {"ready": ready}).scalar() or 0)


def _open_game_or_error(game_id: int) -> dict:
    game = _game_row(game_id)
    if game is None:
        raise GoldError("NOT_FOUND", "El juego no existe.", 404)
    if game["winning_number"] is not None:
        raise GoldError("CLOSED", "Ese juego ya tiene ganador.", 409)
    return game


def _referrer_of(user_id: int) -> Optional[int]:
    """Quien invitó al jugador, si su cuenta sigue activa."""
    row = _one("""
        SELECT r.referrer_user_id AS id, u.deleted_at
        FROM referrals r JOIN users u ON u.id = r.referrer_user_id
        WHERE r.referred_user_id = :uid
        ORDER BY r.created_at ASC
        LIMIT 1
    """, uid=user_id)
    if not row or row["deleted_at"] is not None or int(row["id"]) == user_id:
        return None
    return int(row["id"])


def _referral_commission(ticket: dict) -> Optional[Dict[str, Any]]:
    """
    Registra la comisión de una reserva pagada. Devuelve None si no corresponde.
    Si el registro falla, la aprobación del pago sigue y se avisa al admin.
    """
    value = (get_settings() or {}).get("referral_commission")
    if not value:
        return None
    try:
        with db.session.begin_nested():
            referrer = _referrer_of(ticket["user_id"])
            if referrer is None:
                return None
            value = min(int(value), int(ticket["amount"]))
            reference = f"gold-ticket-{ticket['id']}"
            # Mismas columnas que las comisiones de suscripción. El pago se
            # confirmó a mano ("manual_offline") y es un valor fijo: percent 0
            db.session.execute(text("""
                INSERT INTO referral_commissions (
                    referrer_user_id, referred_user_id, source,
                    product_id, purchase_token, order_id, event_time,
                    amount_micros, currency_code, percent, commission_micros, status
                )
                VALUES (
                    :referrer, :referred, 'manual_offline',
                    'gold', :reference, :reference, NOW(),
                    :amount, 'COP', 0, :commission, 'pending'
                )
                ON CONFLICT (referred_user_id, product_id, purchase_token, order_id)
                DO NOTHING
            """), {"referrer": referrer, "referred": ticket["user_id"],
                   "reference": reference,
                   "amount": int(ticket["amount"]) * 1_000_000,
                   "commission": int(value) * 1_000_000})
    except Exception:
        log.exception("gold referral commission failed (ticket %s)", ticket["id"])
        return {"failed": True, "amount": int(value)}
    return {"failed": False, "amount": int(value)}


def review_ticket(ticket_id: int, approve: bool, admin_id: int) -> Dict[str, Any]:
    """Aprobar (pagó) o rechazar (no pagó y se liberan sus números)."""
    _lock()
    ticket = _one("SELECT * FROM gold_tickets WHERE id = :id", id=ticket_id)
    if ticket is None:
        raise GoldError("NOT_FOUND", "La reserva no existe.", 404)
    game = _open_game_or_error(ticket["game_id"])
    if ticket["status"] != "pending":
        raise GoldError("ALREADY_REVIEWED", "Esa reserva ya fue revisada.", 409)
    # Con el sorteo cumplido nadie más entra: el resultado ya podría saberse
    if approve and game["draw_passed"]:
        raise GoldError("DRAW_PASSED", "Ya llegó la hora del sorteo: no se pueden "
                        "aprobar más pagos. Solo puedes rechazar la reserva.", 409)

    row = _one("""
        UPDATE gold_tickets
        SET status = :status, reviewed_at = NOW(), reviewed_by = :admin
        WHERE id = :id
        RETURNING *
    """, status="approved" if approve else "rejected", admin=admin_id, id=ticket_id)
    commission = _referral_commission(row) if approve else None
    numbers = " ".join(fmt(n) for n in row["numbers"])
    gid = row["game_id"]
    if approve:
        pushes = _notify([row["user_id"]], f"Gold #{gid}: números reservados",
                         f"Confirmamos tu pago. Tus números {numbers} quedaron "
                         "reservados.", "gold_approved", gid)
    else:
        pushes = _notify([row["user_id"]], f"Gold #{gid}: reserva rechazada",
                         f"No se confirmó el pago de los números {numbers} y quedaron "
                         "libres. Puedes volver a escoger.", "gold_rejected", gid)
    db.session.commit()
    _send_pushes(pushes)
    return {**_ticket_json(row), "referral": commission}


def _holders(game_id: int, statuses: tuple) -> List[int]:
    return list(db.session.execute(text("""
        SELECT DISTINCT user_id FROM gold_tickets
        WHERE game_id = :gid AND status = ANY(:statuses)
    """), {"gid": game_id, "statuses": list(statuses)}).scalars())


def schedule_game(game_id: int, data: dict) -> None:
    lottery_id = data.get("lottery_id")
    name = " ".join(str(data.get("lottery_name") or "").split())[:80]
    if lottery_id is not None and type(lottery_id) is not int:
        raise GoldError("INVALID", "Lotería inválida.")
    if lottery_id is None and not name:
        raise GoldError("INVALID", "Elige la lotería.")
    try:
        date = datetime.strptime(str(data.get("date")), "%Y-%m-%d").date()
        time = datetime.strptime(str(data.get("time")), "%H:%M").time()
    except ValueError:
        raise GoldError("INVALID", "Indica la fecha y la hora del sorteo.")

    _lock()
    if _open_game_or_error(game_id)["draw_passed"]:
        raise GoldError("DRAW_PASSED", "Ya llegó la hora del sorteo: no se puede "
                        "reprogramar. Solo puedes publicar el ganador.", 409)
    if db.session.execute(text(
            "SELECT CAST(:d AS date) + CAST(:t AS time) "
            "<= (NOW() AT TIME ZONE 'America/Bogota')"), {"d": date, "t": time}).scalar():
        raise GoldError("INVALID", "La fecha y hora del sorteo deben ser posteriores "
                        "a este momento.")
    db.session.execute(text("""
        UPDATE gold_games
        SET lottery_id = :lid, lottery_name = :name,
            scheduled_date = :d, scheduled_time = :t
        WHERE id = :gid
    """), {"lid": lottery_id, "name": None if lottery_id else name,
           "d": date, "t": time, "gid": game_id})
    game = _game_row(game_id)
    pushes = _notify(
        _holders(game_id, ("pending", "approved")), f"Gold #{game_id} programado",
        f"Se jugará con la lotería {game['lottery']} el {date:%d/%m/%Y} a las "
        f"{time_text(time)}.", "gold_schedule", game_id)
    db.session.commit()
    _send_pushes(pushes)


def set_winner(game_id: int, numbers: Any) -> Dict[str, Any]:
    """Publica juntos los números ganadores, uno por cada premio del juego."""
    if (not isinstance(numbers, list) or not 1 <= len(numbers) <= len(PLACES)
            or any(type(n) is not int or not 0 <= n < CAPACITY for n in numbers)):
        raise GoldError("INVALID", "Cada número ganador va del 00 al 99.")

    _lock()
    game = _open_game_or_error(game_id)
    settings = get_settings()
    if not _ready(settings):
        raise GoldError("NOT_CONFIGURED", "Primero configura el premio en "
                        "Juegos → Gold.", 409)
    prizes = _fixed_prizes(game, settings)
    if len(numbers) != len(prizes):
        raise GoldError(
            "PRIZE_COUNT", f"Este juego tiene {len(prizes)} premio(s): escribe "
            f"{len(prizes)} número(s) ganador(es). Actualiza la pantalla.", 409)
    # Nadie que haya pagado puede perder porque aún no lo habían marcado
    pending = db.session.execute(text(
        "SELECT COUNT(*) FROM gold_tickets WHERE game_id = :gid AND status = 'pending'"
    ), {"gid": game_id}).scalar()
    if pending:
        raise GoldError(
            "PENDING_PAYMENTS",
            f"Hay {pending} reserva(s) pendiente(s) de pago. Apruébalas o recházalas "
            "antes de publicar el ganador.", 409)

    _fix_values(game_id, _fixed_for(game, settings, "price_per_number"), prizes)
    db.session.execute(text("""
        UPDATE gold_games
        SET winning_number = :a, winning_number2 = :b, winning_number3 = :c,
            closed_at = NOW()
        WHERE id = :gid
    """), {**dict(zip("abc", numbers + [None] * (3 - len(numbers)))), "gid": game_id})

    tickets = _all("""
        SELECT user_id, numbers FROM gold_tickets
        WHERE game_id = :gid AND status = 'approved' ORDER BY id
    """, gid=game_id)
    published = (f"El número ganador es {fmt(numbers[0])}." if len(numbers) == 1 else
                 "Números ganadores. " + " · ".join(
                     f"{label}: {fmt(n)}" for label, n in zip(PLACES, numbers)) + ".")
    winners, others, pushes = [], [], []
    by_place = [0] * len(numbers)
    for ticket in tickets:
        found = hits(ticket["numbers"], numbers, prizes)
        if not found:
            others.append(ticket["user_id"])
            continue
        winners.append(ticket["user_id"])
        for h in found:
            by_place[h["place"] - 1] += 1
        total = f" En total: {money(hits_total(found))}." if len(found) > 1 else ""
        pushes += _notify(
            [ticket["user_id"]], f"¡Ganaste el Gold #{game_id}!",
            f"¡Felicidades! Ganaste: {hits_text(found, len(numbers))}.{total} "
            "El organizador te informa cómo se paga.", "gold_you_won", game_id)
    pushes += _notify(others, f"Resultado del Gold #{game_id}",
                      published, "gold_winner", game_id)
    next_id = _open_game_id()
    db.session.commit()
    _send_pushes(pushes)
    return {"winners": len(winners), "winners_by_place": by_place,
            "next_game_id": next_id}
