"""
Clientes sin registrar: personas a las que el administrador les reserva números.

Viven en `users` (así salen en jugadores, reportes y ganadores) marcadas con
is_guest. No tienen contraseña ni correo reales y nunca pueden iniciar sesión.
Su teléfono no bloquea el registro: la persona puede crear su cuenta después y
el administrador le pasa las reservas.
"""
import secrets
from datetime import date
from typing import Any, Dict, List, Optional

from sqlalchemy import text

from app.db.database import db
from app.services.games import games_service as games
from app.services.games.rounds import numbers_out_of_turn, pick_numbers
from app.services.gold import gold_service as gold

DIGITS_ALLOWED = (2, 3, 4, 5)
MAX_NOTE = 500
# Nunca coincide con ningún hash: no hay contraseña que abra esta cuenta
NO_PASSWORD = "!"

_SCHEMA = (
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS is_guest BOOLEAN NOT NULL DEFAULT FALSE",
    "ALTER TABLE users ADD COLUMN IF NOT EXISTS admin_note TEXT",
    # El teléfono sigue siendo único entre cuentas y, aparte, entre clientes
    "CREATE UNIQUE INDEX IF NOT EXISTS ux_users_phone_account "
    "ON users (phone) WHERE NOT is_guest",
    "CREATE UNIQUE INDEX IF NOT EXISTS ux_users_phone_guest "
    "ON users (phone) WHERE is_guest AND deleted_at IS NULL",
    "ALTER TABLE users DROP CONSTRAINT IF EXISTS users_phone_key",
    "DROP INDEX IF EXISTS ux_users_phone",
)


class GuestError(Exception):
    def __init__(self, code: str, message: str, status: int = 400):
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status


def ensure_guest_schema(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                # Los workers arrancan a la vez: crean el esquema por turnos
                conn.execute(text("SELECT pg_advisory_xact_lock(7321)"))
                for sql in _SCHEMA:
                    conn.execute(text(sql))
        except Exception:
            app.logger.exception("ensure_guest_schema failed")


def is_guest(user_id: int) -> bool:
    return bool(db.session.execute(
        text("SELECT is_guest FROM users WHERE id = :id"), {"id": int(user_id)}
    ).scalar())


def _clean(name: Any, phone: Any, note: Any):
    name = " ".join(str(name or "").split())
    phone = "".join(ch for ch in str(phone or "") if ch.isdigit())
    note = str(note or "").strip()
    if not 2 <= len(name) <= 100:
        raise GuestError("INVALID", "Escribe el nombre del cliente.")
    if not 7 <= len(phone) <= 15:
        raise GuestError("INVALID", "El teléfono debe tener entre 7 y 15 dígitos.")
    if len(note) > MAX_NOTE:
        raise GuestError("INVALID", f"La nota admite máximo {MAX_NOTE} caracteres.")
    return name, phone, note


def _account_with_phone(phone: str):
    return db.session.execute(text("""
        SELECT id, name FROM users
        WHERE phone = :p AND NOT is_guest AND deleted_at IS NULL
    """), {"p": phone}).mappings().first()


def _upsert(name: Any, phone: Any, note: Any) -> int:
    """Crea o actualiza el cliente de ese teléfono. No hace commit."""
    name, phone, note = _clean(name, phone, note)
    account = _account_with_phone(phone)
    if account:
        raise GuestError(
            "PHONE_REGISTERED",
            f"Ese teléfono ya es de un usuario registrado ({account['name']}). "
            "Esa persona juega desde su propia cuenta.", 409)
    # Dos reservas a la vez del mismo teléfono no crean dos clientes
    db.session.execute(text("SELECT pg_advisory_xact_lock(7320, hashtext(:p))"),
                       {"p": phone})
    found = db.session.execute(text("""
        SELECT id FROM users WHERE phone = :p AND is_guest AND deleted_at IS NULL
    """), {"p": phone}).scalar()
    if found:
        db.session.execute(text(
            "UPDATE users SET name = :n, admin_note = :note WHERE id = :id"
        ), {"n": name, "note": note, "id": found})
        return int(found)
    token = secrets.token_hex(7)
    return int(db.session.execute(text("""
        INSERT INTO users (name, identification_type_id, identification_number,
                           phone, email, birthdate, password_hash, role_id,
                           is_guest, admin_note)
        VALUES (:n, NULL, :ident, :p, :email, :birth, :pw, 2, TRUE, :note)
        RETURNING id
    """), {"n": name, "ident": f"SR-{token}", "p": phone,
           "email": f"sr-{token}@sin-registro.invalid",
           "birth": date(1900, 1, 1), "pw": NO_PASSWORD, "note": note}).scalar())


def list_guests() -> List[Dict[str, Any]]:
    rows = db.session.execute(text("""
        SELECT id, name, phone, COALESCE(admin_note, '') AS note
        FROM users WHERE is_guest AND deleted_at IS NULL
        ORDER BY lower(name), id
    """)).mappings().all()
    return [dict(r) for r in rows]


def update_guest(guest_id: int, name: Any, phone: Any, note: Any) -> None:
    name, phone, note = _clean(name, phone, note)
    if not is_guest(guest_id):
        raise GuestError("NOT_FOUND", "Ese cliente no existe.", 404)
    taken = db.session.execute(text("""
        SELECT name FROM users
        WHERE phone = :p AND is_guest AND deleted_at IS NULL AND id <> :id
    """), {"p": phone, "id": guest_id}).scalar()
    if taken:
        raise GuestError("PHONE_TAKEN", f"Ese teléfono ya es del cliente {taken}.", 409)
    db.session.execute(text("""
        UPDATE users SET name = :n, phone = :p, admin_note = :note
        WHERE id = :id AND is_guest AND deleted_at IS NULL
    """), {"n": name, "p": phone, "note": note, "id": guest_id})
    db.session.commit()


# ───────────────────────── Números de 2 a 5 cifras ─────────────────────────

def _held_numbers(digits: int) -> set:
    rows = db.session.execute(text("""
        SELECT number FROM number_holds WHERE digits = :d AND expires_at > NOW()
    """), {"d": digits}).fetchall()
    return {int(r[0]) for r in rows}


def _digits_or_error(digits: Any) -> int:
    if digits not in DIGITS_ALLOWED:
        raise GuestError("INVALID", "Modalidad inválida.")
    return digits


def suggest_numbers(digits: Any) -> List[int]:
    digits = _digits_or_error(digits)
    gid = games.find_active_unscheduled_game_id(digits=digits)
    if gid is not None and games._draw_passed(gid):
        raise GuestError("CLOSED", games.CLOSED_MESSAGE, 409)
    numbers = pick_numbers(10 ** digits, games._number_uses(gid),
                           held=_held_numbers(digits))
    if not numbers:
        raise GuestError("NO_NUMBERS", "No hay 5 números disponibles en este "
                         "momento. Inténtalo en unos minutos.", 409)
    return numbers


def reserve_digits(admin_id: int, name: Any, phone: Any, note: Any,
                   digits: Any, numbers: Any) -> Dict[str, Any]:
    digits = _digits_or_error(digits)
    capacity = 10 ** digits
    if (not isinstance(numbers, list) or len(numbers) != 5
            or any(type(n) is not int or not 0 <= n < capacity for n in numbers)
            or len(set(numbers)) != 5):
        raise GuestError("INVALID", f"Escribe 5 números distintos de {digits} cifras.")
    try:
        guest_id = _upsert(name, phone, note)
        gid = games.get_or_create_active_unscheduled_game_id(digits=digits,
                                                             user_id=admin_id)
        uses = games._number_uses(gid)
        held = _held_numbers(digits)
        busy = [n for n in numbers
                if n in held or numbers_out_of_turn(capacity, uses, [n])]
        if busy:
            listed = ", ".join(str(n).zfill(digits) for n in busy)
            raise GuestError("UNAVAILABLE", f"No están disponibles: {listed}. "
                             "Cámbialos por otros.", 409)
        result = games.commit_selection(guest_id, gid, numbers, by_admin=True)
    except Exception:
        db.session.rollback()
        raise
    if not result.get("ok"):
        message = result.get("message") or result.get("error") or "No se pudo reservar."
        if result.get("code") in ("LIMIT_REACHED", "PARTIAL_EXISTS"):
            message = (f"Este cliente ya tiene números en un juego de {digits} cifras "
                       "sin ganador. Podrá volver a jugar cuando se publique.")
        raise GuestError(result.get("code") or "CONFLICT", message, 409)
    return {"game_id": gid, "numbers": list(numbers)}


# ───────────────────────────────── Gold ─────────────────────────────────

def reserve_gold(admin_id: int, name: Any, phone: Any, note: Any, numbers: Any,
                 paid: bool, total: Any, prizes: Any) -> Dict[str, Any]:
    try:
        guest_id = _upsert(name, phone, note)
        result = gold.reserve(guest_id, numbers, total, None, prizes,
                              approved_by=admin_id if paid else None)
    except Exception:
        db.session.rollback()
        raise
    return {"ticket": result["ticket"]}


# ──────────────────────── Pasar a una cuenta propia ────────────────────────

def link_guest(guest_id: int, user_id: int) -> None:
    """Pasa las reservas del cliente a la cuenta que creó con el mismo teléfono."""
    def fail(message: str):
        db.session.rollback()
        raise GuestError("CANNOT_LINK", message, 409)

    guest = db.session.execute(text("""
        SELECT phone, admin_note FROM users
        WHERE id = :id AND is_guest AND deleted_at IS NULL FOR UPDATE
    """), {"id": guest_id}).mappings().first()
    target = db.session.execute(text("""
        SELECT phone FROM users
        WHERE id = :id AND NOT is_guest AND deleted_at IS NULL FOR UPDATE
    """), {"id": user_id}).mappings().first()
    if not guest or not target:
        fail("No se encontró el cliente o la cuenta.")
    if guest["phone"] != target["phone"]:
        fail("La cuenta no tiene el mismo teléfono que el cliente.")

    ids = {"g": guest_id, "u": user_id}

    def exists(sql: str) -> bool:
        return db.session.execute(text(sql), ids).first() is not None

    if exists("""
        SELECT 1 FROM game_numbers n JOIN games g ON g.id = n.game_id
        WHERE n.taken_by = :g AND g.winning_number IS NULL AND COALESCE(
            g.scheduled_date + COALESCE(g.scheduled_time, TIME '23:59:59')
                <= (NOW() AT TIME ZONE 'America/Bogota'), FALSE)
    """) or exists(f"""
        SELECT 1 FROM gold_tickets t JOIN gold_games ON gold_games.id = t.game_id
        WHERE t.user_id = :g AND t.status <> 'rejected'
          AND winning_number IS NULL AND {gold._SQL_DRAW_PASSED}
    """):
        fail("Hay un sorteo cuya hora ya llegó. Publica el ganador y vuelve a intentarlo.")

    if exists("""
        SELECT 1 FROM game_numbers a
        JOIN games ga ON ga.id = a.game_id
        JOIN game_numbers b ON b.taken_by = :u
        JOIN games gb ON gb.id = b.game_id
        WHERE a.taken_by = :g AND (ga.id = gb.id OR (
            COALESCE(ga.digits, 3) = COALESCE(gb.digits, 3)
            AND ga.winning_number IS NULL AND gb.winning_number IS NULL))
    """) or exists("""
        SELECT 1 FROM gold_tickets a
        JOIN gold_tickets b ON b.game_id = a.game_id AND b.user_id = :u
        WHERE a.user_id = :g AND a.status <> 'rejected' AND b.status <> 'rejected'
    """):
        fail("La cuenta y el cliente tienen números en el mismo juego (o en dos "
             "juegos abiertos de la misma modalidad). No se pueden unir todavía.")

    for sql in (
        "UPDATE game_numbers SET taken_by = :u WHERE taken_by = :g",
        "UPDATE gold_tickets SET user_id = :u WHERE user_id = :g",
        "UPDATE games SET user_id = :u WHERE user_id = :g",
        "UPDATE notifications SET user_id = :u WHERE user_id = :g",
        "DELETE FROM number_holds WHERE user_id = :g",
    ):
        db.session.execute(text(sql), ids)
    if guest["admin_note"]:
        db.session.execute(text(
            "UPDATE users SET admin_note = :note WHERE id = :u"
        ), {"note": guest["admin_note"], "u": user_id})
    db.session.execute(text("DELETE FROM users WHERE id = :g AND is_guest"), ids)
    db.session.commit()
