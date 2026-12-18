# backend/app/services/games/games_service.py
from typing import List, Tuple
from flask import current_app
from sqlalchemy import text
from app.db.database import db
from app.services.games import modes_service
from app.models.game_models import Game
from app.services.games.rounds import numbers_out_of_turn, pick_numbers
from app.subscriptions.models import UserSubscription
from sqlalchemy import or_
from datetime import datetime, timezone
import logging
import random
import threading

# Generador criptográfico: los números no se pueden predecir observando sorteos previos
_rng = random.SystemRandom()
from app.services.admin.games_service import time_text
from app.services.notify.push_sender import send_bulk_push
from app.security.guards import is_admin
from app.subscriptions.service import get_status as get_sub_status  # 👈 NUEVO

class NoNumbersAvailable(Exception):
    """No quedan 5 números sin reservar ni apartar."""

class ModeClosed(Exception):
    """El administrador bloqueó esa modalidad."""


class ReservationsClosed(Exception):
    """Llegó la hora del sorteo: no se reparten más números."""

CLOSED_MESSAGE = (
    "Las reservas de este juego ya cerraron porque llegó la hora del sorteo. "
    "Podrás jugar cuando se anuncie el ganador."
)

def _draw_passed(game_id: int) -> bool:
    """
    True si llegó la fecha y hora programadas (en hora de Colombia). Sin fecha
    el juego no cierra; con fecha y sin hora, cierra al terminar ese día.
    Evita que alguien juegue cuando ya se conoce el resultado.
    """
    return bool(db.session.execute(text("""
        SELECT COALESCE(
            scheduled_date + COALESCE(scheduled_time, TIME '23:59:59')
                <= (NOW() AT TIME ZONE 'America/Bogota'),
            FALSE)
        FROM games WHERE id = :gid
    """), {"gid": game_id}).scalar())

def _is_user_pro(user_id: int) -> bool:
    """
    True si el usuario tiene acceso PRO vigente:
      - current_period_end > ahora (UTC)
      - status en estados que permiten acceso (active, canceled, grace, on_hold, paused)
    No depende de la columna is_active (evita quedarnos pegados).
    """
    if is_admin(user_id):
        return True
    try:
        sub = (
            UserSubscription.query
            .filter_by(user_id=int(user_id), entitlement="pro")
            .first()
        )
        if not sub:
            return False

        end = getattr(sub, "current_period_end", None)
        if end is None:
            return False

        # normaliza a aware UTC
        if getattr(end, "tzinfo", None) is None:
            end = end.replace(tzinfo=timezone.utc)
        now = datetime.now(timezone.utc)

        period_active = end > now
        status = (getattr(sub, "status", "") or "").lower()

        return period_active and status in ("active", "canceled", "grace", "on_hold", "paused")
    except Exception:
        return False

def _user_max_digits(user_id: int) -> int:
    """
    Devuelve el máximo de cifras que el usuario puede jugar según su plan:
    - 0  => sin PRO / sin plan válido
    - 3  => plan 20k (solo 3 cifras)
    - 4  => plan 60k (3 y 4 cifras)
    """
    try:
        status = get_sub_status(user_id)
        if not getattr(status, "is_premium", False):
            return 0
        max_digits = getattr(status, "max_digits", None)
        return int(max_digits) if max_digits is not None else 0
    except Exception:
        return 0
  
def _max_number_for_digits(digits: int) -> int:
    """Máximo número permitido según dígitos (3 → 999, 4 → 9999)."""
    return (10 ** digits) - 1


def _capacity_for_digits(digits: int) -> int:
    """Cuántos números caben en el juego (3 → 1000, 4 → 10000)."""
    return 10 ** digits


def _generate_preview_numbers(k: int = 5, digits: int = 3) -> list[int]:
    """
    Solo para mostrar algo en pantalla; NO toca DB.
    Genera k números únicos en el rango [0, max].
    """
    max_value = _max_number_for_digits(digits)
    population = range(0, max_value + 1)

    if k > len(population):
        k = len(population)

    return _rng.sample(population, k)

# ===== Números apartados mientras el jugador decide si reserva =====
HOLD_MINUTES = 10

_HOLDS_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS number_holds (
    digits     SMALLINT NOT NULL,
    number     INTEGER NOT NULL,
    user_id    INTEGER NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (digits, number)
)
"""

# Antes cada número solo podía salir una vez por juego. Ahora se repite por
# vueltas: se quita esa restricción y solo se impide que un mismo jugador tenga
# el número dos veces.
_DROP_UNIQUE_NUMBER_SQL = """
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT i.indexrelid::regclass::text AS index_name, c.conname
        FROM pg_index i
        LEFT JOIN pg_constraint c
               ON c.conindid = i.indexrelid AND c.contype = 'u'
        WHERE i.indrelid = to_regclass('public.game_numbers')
          AND i.indisunique
          AND NOT i.indisprimary
          AND (SELECT array_agg(a.attname::text ORDER BY a.attname::text)
               FROM pg_attribute a
               WHERE a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey))
              = ARRAY['game_id', 'number']
    LOOP
        IF r.conname IS NOT NULL THEN
            EXECUTE format('ALTER TABLE public.game_numbers DROP CONSTRAINT %I', r.conname);
        ELSE
            EXECUTE format('DROP INDEX %s', r.index_name);
        END IF;
    END LOOP;
END $$
"""

_PLAYER_NUMBER_INDEX_SQL = """
CREATE UNIQUE INDEX IF NOT EXISTS uq_game_number_per_player
    ON public.game_numbers (game_id, taken_by, number)
"""

def ensure_game_tables(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                conn.execute(text(_HOLDS_TABLE_SQL))
        except Exception:
            app.logger.exception("ensure_game_tables failed")
        try:
            with db.engine.begin() as conn:
                # Los workers arrancan a la vez: migra uno solo cada vez
                conn.execute(text("SELECT pg_advisory_xact_lock(7300, 0)"))
                conn.execute(text(_DROP_UNIQUE_NUMBER_SQL))
                conn.execute(text(_PLAYER_NUMBER_INDEX_SQL))
        except Exception:
            app.logger.exception("game_numbers rounds migration failed")

def _lock_numbers(digits: int) -> None:
    """Turno único por tipo de juego; se libera al terminar la transacción."""
    db.session.execute(
        text("SELECT pg_advisory_xact_lock(7301, :digits)"), {"digits": digits}
    )

def _number_uses(game_id: int | None) -> dict[int, int]:
    """Cuántas veces se ha reservado cada número en el juego."""
    if game_id is None:
        return {}
    rows = db.session.execute(text("""
        SELECT number, COUNT(*)
        FROM game_numbers
        WHERE game_id = :gid
        GROUP BY number
    """), {"gid": game_id}).fetchall()
    return {int(r[0]): int(r[1]) for r in rows}

def _held_by_others(user_id: int, digits: int, numbers: List[int]) -> bool:
    return db.session.execute(text("""
        SELECT 1 FROM number_holds
        WHERE digits = :digits
          AND number = ANY(:numbers)
          AND user_id <> :uid
          AND expires_at > NOW()
        LIMIT 1
    """), {"digits": digits, "numbers": list(numbers), "uid": user_id}).first() is not None

def _held_by_user(user_id: int, digits: int, numbers: List[int]) -> bool:
    """True si el servidor le entregó todos esos números y siguen apartados."""
    return db.session.execute(text("""
        SELECT COUNT(*) FROM number_holds
        WHERE digits = :digits
          AND number = ANY(:numbers)
          AND user_id = :uid
          AND expires_at > NOW()
    """), {"digits": digits, "numbers": list(numbers), "uid": user_id}).scalar() == len(numbers)

def _release_holds(user_id: int, digits: int) -> None:
    db.session.execute(text("""
        DELETE FROM number_holds WHERE digits = :digits AND user_id = :uid
    """), {"digits": digits, "uid": user_id})

def _hold_free_numbers(user_id: int, game_id: int | None, digits: int) -> List[int]:
    """
    Elige 5 números de la vuelta en curso que no estén apartados por otro y los
    aparta para este jugador. El commit de la transacción lo hace quien llama.
    Devuelve [] si no hay 5 disponibles en este momento.
    """
    _lock_numbers(digits)
    _release_holds(user_id, digits)  # sus apartados anteriores quedan libres
    db.session.execute(text("""
        DELETE FROM number_holds WHERE digits = :digits AND expires_at <= NOW()
    """), {"digits": digits})

    held = db.session.execute(text("""
        SELECT number FROM number_holds WHERE digits = :digits
    """), {"digits": digits}).fetchall()
    own = _get_user_numbers(user_id, game_id) if game_id is not None else []

    # Si quiere cambiar, lo que ya tiene cuenta como entregado: los nuevos salen
    # de lo pendiente. Los viejos vuelven al reparto cuando los libera.
    numbers = pick_numbers(
        _capacity_for_digits(digits),
        _number_uses(game_id),
        held={int(r[0]) for r in held},
        own=own,
    )
    if not numbers:
        return []

    for n in numbers:
        db.session.execute(text("""
            INSERT INTO number_holds (digits, number, user_id, expires_at)
            VALUES (:digits, :n, :uid, NOW() + make_interval(mins => :mins))
        """), {"digits": digits, "n": n, "uid": user_id, "mins": HOLD_MINUTES})
    return numbers

# ===== Aviso de sorteo programado para quien reserva después =====
def _add_schedule_notification(user_id: int, game_id: int) -> dict | None:
    """
    Crea el mismo aviso 'schedule_set' que genera el administrador al programar.
    Devuelve sus datos, o None si el juego no está programado o ya tenía el aviso.
    Un fallo aquí nunca debe tumbar la reserva.
    """
    try:
        with db.session.begin_nested():
            row = db.session.execute(text("""
                WITH sched AS (
                    SELECT g.id,
                           COALESCE(l.name, g.lottery_name, '') AS lottery,
                           to_char(g.scheduled_date, 'YYYY-MM-DD') AS d,
                           to_char(g.scheduled_time, 'HH24:MI') AS t
                    FROM games g
                    LEFT JOIN lotteries l ON l.id = g.lottery_id
                    WHERE g.id = :gid
                      AND g.scheduled_date IS NOT NULL
                      AND g.scheduled_time IS NOT NULL
                      AND g.winning_number IS NULL
                )
                INSERT INTO notifications (user_id, title, body, data)
                SELECT :uid,
                       CONCAT('Juego #', s.id, ' programado'),
                       CONCAT('El administrador ha indicado que se jugará con la lotería ',
                              s.lottery, ' el ', s.d, ' a las ',
                              to_char(s.t::time, 'FMHH12:MI') || CASE WHEN EXTRACT(HOUR FROM s.t::time) < 12 THEN ' a. m.' ELSE ' p. m.' END),
                       jsonb_build_object('type', 'schedule_set', 'game_id', s.id,
                                          'lottery', s.lottery, 'date', s.d, 'time', s.t)
                FROM sched s
                WHERE NOT EXISTS (
                    SELECT 1 FROM notifications n
                    WHERE n.user_id = :uid
                      AND n.data->>'type' = 'schedule_set'
                      AND n.data->>'game_id' = s.id::text
                      AND n.data->>'lottery' = s.lottery
                      AND n.data->>'date' = s.d
                      AND n.data->>'time' = s.t
                )
                RETURNING data->>'game_id', data->>'lottery', data->>'date', data->>'time'
            """), {"uid": user_id, "gid": game_id}).first()
    except Exception:
        logging.getLogger(__name__).exception("schedule notification failed")
        return None

    if row is None:
        return None
    return {"game_id": int(row[0]), "lottery": row[1], "date": row[2], "time": row[3]}

def _user_push_tokens(user_id: int) -> list[str]:
    try:
        with db.session.begin_nested():
            rows = db.session.execute(text("""
                SELECT device_token FROM device_tokens
                WHERE user_id = :uid AND COALESCE(revoked, FALSE) = FALSE
            """), {"uid": user_id}).fetchall()
        return [str(r[0]) for r in rows if r[0]]
    except Exception:
        logging.getLogger(__name__).exception("push tokens lookup failed")
        return []

def _send_push_in_background(tokens: list[str], notice: dict) -> None:
    """El push puede tardar varios segundos: no debe demorar la reserva."""
    app = current_app._get_current_object()

    def _send():
        try:
            with app.app_context():
                send_bulk_push(
                    tokens,
                    f"Juego #{notice['game_id']} programado",
                    f"{notice['lottery']} · {notice['date']} "
                    f"{time_text(notice['time'])}",
                    # FCM solo admite textos en data
                    data={"type": "schedule_set", "screen": "game_detail",
                          **{k: str(v) for k, v in notice.items()}},
                )
        except Exception:
            logging.getLogger(__name__).exception("schedule push failed")

    threading.Thread(target=_send, daemon=True).start()

def find_active_unscheduled_game_id(digits: int = 3) -> int | None:
    """
    Devuelve el id del ÚLTIMO juego abierto sin ganador (si existe)
    para el tipo de juego indicado (digits = 3 o 4).
    NO crea nada.
    """
    row = db.session.execute(text("""
        SELECT id
        FROM games
        WHERE state_id = 1
          AND winning_number IS NULL
          AND digits = :digits
        ORDER BY id DESC
        LIMIT 1
    """), {"digits": digits}).first()
    return int(row[0]) if row else None

def _count_user_numbers_in_game(user_id: int, game_id: int) -> int:
    return int(db.session.execute(text("""
        SELECT COUNT(*)
        FROM game_numbers
        WHERE game_id = :gid
          AND taken_by = :uid
    """), {"gid": game_id, "uid": user_id}).scalar() or 0)

def get_current_open_game_id(digits: int | None = None) -> int | None:
    """
    Juego abierto actual. Si se pasa digits, filtra por tipo de juego.
    """
    params: dict = {}
    where = """
        WHERE state_id = 1
          AND winning_number IS NULL
    """
    if digits is not None:
        where += " AND digits = :digits"
        params["digits"] = digits

    row = db.session.execute(text(f"""
        SELECT id
        FROM games
        {where}
        ORDER BY id DESC
        LIMIT 1
    """), params).first()

    return int(row[0]) if row else None

def _get_user_numbers(user_id: int, game_id: int) -> list[int]:
    rows = db.session.execute(text("""
        SELECT number
        FROM game_numbers
        WHERE game_id = :gid AND taken_by = :uid
        ORDER BY position ASC
    """), {"gid": game_id, "uid": user_id}).fetchall()
    return [int(r[0]) for r in rows]


def _find_user_active_game(user_id: int, digits: int) -> tuple[int, int] | None:
    """
    Juego ACTIVO del usuario para ese tipo de juego: tiene números en él y
    todavía no hay ganador. Un juego lleno (state_id = 2) esperando el sorteo
    sigue activo. Devuelve (game_id, state_id) o None.
    """
    row = db.session.execute(text("""
        SELECT g.id, g.state_id
        FROM games g
        WHERE g.winning_number IS NULL
          AND COALESCE(g.digits, 3) = :digits
          AND EXISTS (
              SELECT 1 FROM game_numbers gn
              WHERE gn.game_id = g.id AND gn.taken_by = :uid
          )
        ORDER BY g.id ASC
        LIMIT 1
    """), {"uid": user_id, "digits": digits}).first()
    return (int(row[0]), int(row[1])) if row else None


def get_current_selection(user_id: int, digits: int = 3) -> dict:
    """
    Devuelve la selección del usuario en su juego ACTIVO (sin ganador)
    para el tipo de juego indicado, aunque el juego ya esté lleno.
    Si no hay 5 números, retorna NOT_FOUND.
    """
    active = _find_user_active_game(user_id, digits)
    if active is None:
        return {"ok": False, "code": "NOT_FOUND", "message": "Sin juego activo."}

    gid = active[0]
    nums = _get_user_numbers(user_id, gid)
    if len(nums) < 5:
        return {"ok": False, "code": "NOT_FOUND", "message": "Sin selección en juego activo."}

    return {"ok": True, "data": {"game_id": gid, "numbers": nums, "user_id_used": user_id}}

# ===== Utilidades =====
def get_or_create_active_unscheduled_game_id(
    digits: int,
    user_id: int | None,
) -> int:
    """
    Usa/crea el ÚNICO juego ABIERTO sin ganador para ese digits.
    (state_id = 1 y winning_number IS NULL y digits = 3/4).
    """
    _lock_numbers(digits)  # evita que dos reservas a la vez creen dos juegos
    params = {"digits": digits}
    row = db.session.execute(text("""
        SELECT id
        FROM games
        WHERE state_id = 1
          AND winning_number IS NULL
          AND digits = :digits
        ORDER BY id DESC
        LIMIT 1
        FOR UPDATE
    """), params).first()

    if row:
        return int(row[0])

    # No hay juego abierto -> crea uno nuevo
    g = Game(user_id=user_id, state_id=1, digits=digits)
    db.session.add(g)
    db.session.flush()  # obtiene g.id sin commit
    return g.id

def generate_five_available(
    user_id: int | None,
    digits: int = 3,
    avoid_game_id: int | None = None,
) -> Tuple[int | None, List[int]]:
    """
    - PRO con plan suficiente: muestra 5 números libres del juego abierto.
    - Sin PRO o plan insuficiente: devuelve preview local (game_id=None).
    """
    # Si su juego activo ya está lleno o llegó la hora del sorteo, no se le
    # ofrecen números nuevos: se devuelven los que ya tiene.
    if user_id:
        active = _find_user_active_game(int(user_id), digits)
        if active and (active[1] != 1 or _draw_passed(active[0])):
            own = _get_user_numbers(int(user_id), active[0])
            if len(own) == 5:
                return active[0], own

    blocked = modes_service.closed_message(digits)
    if blocked:
        raise ModeClosed(blocked)

    is_premium = user_id and _is_user_pro(int(user_id))

    # Usuario sin PRO: solo preview local, nunca crea juegos
    if not is_premium:
        gid = find_active_unscheduled_game_id(digits=digits)
        if gid is None:
            return None, _generate_preview_numbers(k=5, digits=digits)

        numbers = pick_numbers(_capacity_for_digits(digits), _number_uses(gid))
        return gid, numbers

    # Usuario PRO: verificar que su plan permite esos dígitos
    allowed_digits = _user_max_digits(int(user_id))
    if digits > allowed_digits:
        raise PermissionError(f"Tu plan actual no permite jugar {digits} cifras.")

    # 👉 Buscar juego abierto SIN crear uno nuevo
    gid = find_active_unscheduled_game_id(digits=digits)

    if gid is not None and _draw_passed(gid):
        raise ReservationsClosed()

    numbers = _hold_free_numbers(int(user_id), gid, digits)
    if not numbers:
        raise NoNumbersAvailable()

    return gid, numbers


def commit_selection_auto(user_id: int, numbers: List[int], digits: int = 3) -> dict:
    """
    Si NO hay juego abierto → crea uno y reserva ahí.
    Si YA hay juego abierto → reserva ahí.
    """
    # Verificar plan (todos los modos requieren suscripción, incluyendo 2 cifras)
    allowed_digits = _user_max_digits(user_id)
    if digits > allowed_digits:
        return {
            "ok": False,
            "code": "DIGITS_NOT_ALLOWED",
            "error": f"Tu plan actual no permite jugar {digits} cifras."
        }

    blocked = modes_service.closed_message(digits)
    if blocked:
        return {"ok": False, "code": "MODE_CLOSED", "error": blocked, "message": blocked}

    # Usa el juego abierto; crea uno solo si no existe
    gid = get_or_create_active_unscheduled_game_id(digits=digits, user_id=user_id)

    return commit_selection(user_id, gid, numbers)

def commit_selection(user_id: int, game_id: int, numbers: List[int],
                     by_admin: bool = False) -> dict:
    """
    Intenta guardar exactamente 5 números para el juego dado.
    - Si otro jugador tomó alguno, devuelve conflicto.
    - Si el juego se cerró en el camino, obliga a volver a jugar.

    by_admin: el administrador reserva para un cliente sin cuenta, que no
    tiene suscripción. Solo lo usan las rutas protegidas del administrador.
    """
    # Sanitizar entrada
    if len(numbers) != 5:
        return {"ok": False, "error": "Debes enviar exactamente 5 números."}
    if len(set(numbers)) != 5:
        return {"ok": False, "error": "Los 5 números deben ser distintos."}

    # Se toma el turno del tipo de juego antes de leer su estado, para que nadie
    # cambie los conteos mientras se validan los números
    game_digits = db.session.execute(
        text("SELECT COALESCE(digits, 3) FROM games WHERE id = :gid"),
        {"gid": game_id},
    ).scalar()
    row = None
    if game_digits is not None:
        _lock_numbers(int(game_digits))
        row = db.session.execute(text("""
            SELECT COALESCE(digits, 3) AS digits, winning_number, state_id
            FROM games
            WHERE id = :gid
            FOR SHARE
        """), {"gid": game_id}).fetchone()

    if row is None:
        db.session.rollback()
        return {"ok": False, "code": "NOT_FOUND", "error": "Juego inexistente."}

    digits = int(row[0] or 3)
    max_number = _max_number_for_digits(digits)
    capacity = _capacity_for_digits(digits)

    blocked = modes_service.closed_message(digits)
    if blocked:
        db.session.rollback()
        return {"ok": False, "code": "MODE_CLOSED", "error": blocked, "message": blocked}

    # Rango según tipo de juego (3 cifras → 0-999, 4 cifras → 0-9999)
    if any((n < 0 or n > max_number) for n in numbers):
        return {
            "ok": False,
            "error": f"Cada número debe estar entre 0 y {max_number}."
        }

    # Todos los modos requieren suscripción activa con el plan correcto
    if not by_admin and not _is_user_pro(user_id):
        return {
            "ok": False,
            "code": "NOT_PREMIUM",
            "error": "Necesitas una suscripción para reservar."
        }

    user_allowed_digits = 5 if by_admin else _user_max_digits(user_id)
    if digits > user_allowed_digits:
        return {
            "ok": False,
            "code": "DIGITS_NOT_ALLOWED",
            "error": f"Tu plan actual no permite jugar {digits} cifras."
        }

    winning_number, state_id = row[1], row[2]

    # Serializa los commits del mismo usuario y tipo de juego (doble toque / 2 dispositivos)
    db.session.execute(
        # 7310 + digits: espacio propio, distinto del candado de _lock_numbers (7301)
        text("SELECT pg_advisory_xact_lock(:ns, :uid)"),
        {"ns": 7310 + digits, "uid": user_id},
    )

    # ⛔ Un solo juego activo por tipo: si tiene números en otro juego sin ganador,
    # o en este mismo ya lleno, no puede volver a reservar.
    active = _find_user_active_game(user_id, digits)
    if active and (active[0] != game_id or active[1] != 1):
        current_numbers = _get_user_numbers(user_id, active[0])
        db.session.rollback()
        msg = (
            f"Ya tienes un juego activo de {digits} cifras (juego #{active[0]}). "
            "Podrás volver a jugar cuando se anuncie el ganador."
        )
        return {
            "ok": False,
            "code": "LIMIT_REACHED",
            "error": msg,
            "message": msg,
            "data": {"game_id": active[0], "numbers": current_numbers, "user_id_used": user_id}
        }

    # 1) Cerrado por el admin o ya con ganador
    if winning_number is not None or (state_id == 2):
        db.session.rollback()
        return {
            "ok": False,
            "code": "GAME_SWITCHED",
            "error": "El juego ya fue cerrado. Vuelve a jugar."
        }

    # 2) Llegó la hora del sorteo
    if _draw_passed(game_id):
        db.session.rollback()
        return {
            "ok": False,
            "code": "RESERVATIONS_CLOSED",
            "error": CLOSED_MESSAGE,
            "message": CLOSED_MESSAGE,
        }

    # ⛔ Tope por usuario en este juego: no permitir segundo commit ni parciales
    current_count = _count_user_numbers_in_game(user_id, game_id)

    if current_count >= 5:
        # Ya tiene su selección completa en este juego
        rows = db.session.execute(text("""
            SELECT number
            FROM game_numbers
            WHERE game_id = :gid AND taken_by = :uid
            ORDER BY position ASC
        """), {"gid": game_id, "uid": user_id}).fetchall()
        current_numbers = [int(r[0]) for r in rows[:5]]
        db.session.rollback()
        return {
            "ok": False,
            "code": "LIMIT_REACHED",
            "error": "Ya tienes 5 números reservados para este juego.",
            "data": {"game_id": game_id, "numbers": current_numbers, "user_id_used": user_id}
        }

    if 0 < current_count < 5:
        # Estado parcial: fuerza liberar primero para evitar acumulaciones invisibles entre dispositivos
        rows = db.session.execute(text("""
            SELECT number
            FROM game_numbers
            WHERE game_id = :gid AND taken_by = :uid
            ORDER BY position ASC
        """), {"gid": game_id, "uid": user_id}).fetchall()
        current_numbers = [int(r[0]) for r in rows]
        db.session.rollback()
        return {
            "ok": False,
            "code": "PARTIAL_EXISTS",
            "error": "Ya tienes números reservados parciales en este juego. Libera tu selección para reemplazarla.",
            "data": {"game_id": game_id, "numbers": current_numbers, "user_id_used": user_id}
        }

    # Inserción atómica; RETURNING dice cuántos se insertaron de verdad
    sql = text("""
        WITH ins AS (
          INSERT INTO game_numbers (game_id, number, position, taken_by)
          VALUES
            (:gid, :n1, 1, :uid),
            (:gid, :n2, 2, :uid),
            (:gid, :n3, 3, :uid),
            (:gid, :n4, 4, :uid),
            (:gid, :n5, 5, :uid)
          ON CONFLICT DO NOTHING
          RETURNING id
        )
        SELECT COUNT(*) FROM ins;
    """)

    # Nadie puede quedarse con números apartados para otro jugador. Si los suyos
    # ya no están apartados (vencieron), no pueden adelantarse a la vuelta
    if _held_by_others(user_id, digits, numbers) or (
        not _held_by_user(user_id, digits, numbers)
        and numbers_out_of_turn(capacity, _number_uses(game_id), numbers)
    ):
        res = 0
    else:
        res = db.session.execute(sql, {
            "gid": game_id,
            "uid": user_id,
            "n1": numbers[0], "n2": numbers[1], "n3": numbers[2],
            "n4": numbers[3], "n5": numbers[4],
        }).scalar()

    if res == 5:
        _release_holds(user_id, digits)
        # Si el sorteo ya estaba programado, avisar también a quien reserva después
        schedule_notice = _add_schedule_notification(user_id, game_id)
        push_tokens = _user_push_tokens(user_id) if schedule_notice else []

        db.session.commit()

        if push_tokens:
            _send_push_in_background(push_tokens, schedule_notice)

        return {
            "ok": True,
            # El juego solo se cierra cuando se anuncia el ganador
            "game_completed": False,
            "user_id_used": user_id,
            "game_id": game_id,
            "numbers": list(numbers),
        }

    # Si no insertó los 5, deshacer y avisar conflicto
    db.session.rollback()
    return {
        "ok": False,
        "code": "CONFLICT",
        "error": "Alguno(s) de los números ya no están disponibles. Vuelve a jugar."
    }


# ===== Liberar selección anterior (reemplazo) =====

def release_selection(user_id: int, game_id: int) -> dict:
    """
    Borra de game_numbers todas las filas reservadas por este usuario en ese juego.
    Devuelve:
      - {"ok": True, "released": N} si borró N filas (N puede ser 0..5)
      - {"ok": False, "error": "..."} si algo falló
    """
    try:
        game = db.session.execute(text("""
            SELECT state_id, winning_number
            FROM games
            WHERE id = :gid
            FOR UPDATE
        """), {"gid": game_id}).first()

        # Juego ya con ganador: es historial, no se borra nada
        if game is None or game[1] is not None:
            db.session.rollback()
            return {"ok": True, "released": 0}

        # Juego lleno esperando sorteo: la selección queda bloqueada
        if game[0] != 1 and _count_user_numbers_in_game(user_id, game_id) > 0:
            db.session.rollback()
            return {
                "ok": False,
                "code": "GAME_LOCKED",
                "error": "Tu juego ya se completó y está esperando el sorteo. No puedes cambiar tus números.",
            }

        if _draw_passed(game_id) and _count_user_numbers_in_game(user_id, game_id) > 0:
            db.session.rollback()
            return {
                "ok": False,
                "code": "GAME_LOCKED",
                "error": "Las reservas ya cerraron porque llegó la hora del "
                         "sorteo. No puedes cambiar tus números.",
            }

        res = db.session.execute(text("""
            DELETE FROM game_numbers
            WHERE game_id = :gid
              AND taken_by = :uid
            RETURNING id;
        """), {"gid": game_id, "uid": user_id})

        released = len(res.fetchall())  # cuántas filas borró
        db.session.commit()

        return {"ok": True, "released": released}

    except Exception as e:
        db.session.rollback()
        return {"ok": False, "error": f"release_failed: {e}"}

def get_last_selection(user_id: int) -> dict:
    """
    Devuelve la última selección COMPLETA (5 números) del usuario.
    Si no hay, retorna {"ok": False, "code": "NOT_FOUND"}.
    """
    try:
        row = db.session.execute(text("""
            SELECT g.id AS game_id
            FROM games g
            JOIN game_numbers gn ON gn.game_id = g.id
            WHERE gn.taken_by = :uid
            GROUP BY g.id
            HAVING COUNT(*) >= 5
            ORDER BY g.id DESC
            LIMIT 1
        """), {"uid": user_id}).fetchone()

        if row is None:
            return {"ok": False, "code": "NOT_FOUND", "message": "Sin selección previa"}

        gid = int(row[0])

        nums = db.session.execute(text("""
            SELECT number
            FROM game_numbers
            WHERE game_id = :gid AND taken_by = :uid
            ORDER BY position ASC
        """), {"gid": gid, "uid": user_id}).fetchall()

        numbers = [int(r[0]) for r in nums]
        if len(numbers) < 5:
            return {"ok": False, "code": "NOT_FOUND", "message": "Sin selección previa"}

        return {"ok": True, "data": {"game_id": gid, "numbers": numbers, "user_id_used": user_id}}
    except Exception as e:
        return {"ok": False, "code": "ERROR", "message": f"{e}"}

def set_winner(game_id: int, winning_number: int) -> tuple[bool, str | None]:
    try:
        # 1) Tomar lock de la fila y leer dígitos + estado actual
        row = db.session.execute(text("""
            SELECT id, digits, winning_number, state_id
            FROM games
            WHERE id = :gid
            FOR UPDATE
        """), {"gid": game_id}).first()

        if row is None:
            return False, "Juego no encontrado"

        _gid, digits_db, current_winner, state_id = row

        # Si ya tiene ganador o está cerrado, no hacemos nada
        if current_winner is not None or state_id == 2:
            db.session.rollback()
            return False, "El juego ya fue cerrado"

        # 2) Normalizar digits
        digits = digits_db
        if digits is None:
            inferred = len(str(winning_number))
            if inferred in (2, 3, 4, 5):
                digits = inferred
            else:
                digits = 3

        else:
            try:
                digits = int(digits)
            except (TypeError, ValueError):
                digits = 3

        if digits < 1 or digits > 6:
            digits = 3

        # 3) Validar rango del ganador
        max_val = (10 ** digits) - 1
        if winning_number < 0 or winning_number > max_val:
            db.session.rollback()
            return (
                False,
                f"winning_number fuera de rango para juego de {digits} cifras (0..{max_val})"
            )

        # 4) Cerrar este juego
        db.session.execute(text("""
            UPDATE games
            SET winning_number = :wn,
                state_id       = 2,
                played_at      = NOW(),
                digits         = :digits
            WHERE id = :gid
        """), {
            "gid": game_id,
            "wn": winning_number,
            "digits": digits,
        })

        # 5) Crear SIEMPRE un juego nuevo ABIERTO con los mismos dígitos
        db.session.execute(text("""
            INSERT INTO games (state_id, digits, played_at)
            VALUES (1, :digits, NOW())
        """), {"digits": digits})

        db.session.commit()
        return True, None

    except Exception as e:
        db.session.rollback()
        return False, str(e)



def list_user_history(conn, user_id: int, page: int, per_page: int, max_digits: int = 5) -> dict:
    """
    Devuelve el historial paginado de juegos en los que el usuario participó.
    max_digits: muestra solo juegos con g.digits <= max_digits.
      - free users → max_digits=2 (solo 2 cifras)
      - PRO básico  → max_digits=3
      - PRO avanzado→ max_digits=4
      - PRO máximo  → max_digits=5
    """
    try:
        offset = max(0, (int(page) - 1) * int(per_page))
        limit = max(1, int(per_page))
        cur = conn.cursor()

        digits_clause = "AND g.digits <= %s"

        count_params = [user_id, max_digits]

        cur.execute(
            f"""
            SELECT COUNT(*) FROM (
              SELECT gn.game_id
              FROM game_numbers gn
              JOIN games g ON g.id = gn.game_id
              WHERE gn.taken_by = %s
              {digits_clause}
              GROUP BY gn.game_id
            ) t;
            """,
            count_params,
        )
        total = int(cur.fetchone()[0])

        list_params = [user_id, max_digits, limit, offset]

        cur.execute(
            f"""
            SELECT
            g.id AS game_id,
            g.state_id,
            g.winning_number,
            COALESCE(g.lottery_name, l.name) AS lottery_name,
            g.scheduled_date,
            g.scheduled_time,
            g.played_at,
            ARRAY_AGG(gn.number ORDER BY gn.position) AS numbers,
            COALESCE(g.digits, 3) AS digits
            FROM games g
            JOIN game_numbers gn ON gn.game_id = g.id
            LEFT JOIN lotteries l ON l.id = g.lottery_id
            WHERE gn.taken_by = %s
            {digits_clause}
            GROUP BY
            g.id, g.state_id, g.winning_number,
            COALESCE(g.lottery_name, l.name),
            g.scheduled_date, g.scheduled_time, g.played_at, g.digits
            ORDER BY g.id DESC
            LIMIT %s OFFSET %s;
            """,
            list_params,
        )

        rows = cur.fetchall()
        cur.close()

        items = []
        for r in rows:
            items.append({
                "game_id": int(r[0]),
                "state_id": int(r[1]) if r[1] is not None else None,
                "winning_number": int(r[2]) if r[2] is not None else None,
                "lottery_name": r[3],
                "scheduled_date": r[4].isoformat() if r[4] else None,
                "scheduled_time": str(r[5]) if r[5] else None,
                "played_at": r[6].isoformat() if r[6] else None,
                "numbers": [int(n) for n in (r[7] or [])],
                "digits": int(r[8]) if r[8] is not None else 3,
            })

        return {
            "ok": True,
            "page": int(page),
            "per_page": int(per_page),
            "total": total,
            "items": items,
        }

    except Exception as e:
        try:
            cur.close()
        except Exception:
            pass
        return {"ok": False, "message": f"history_error: {e}"}


def count_user_wins(user_id: int) -> int:
    """
    Cantidad de juegos que el usuario ha ganado.

    Un juego cuenta como ganado cuando ya tiene número ganador y ese número
    está entre los que el usuario reservó (misma regla que el historial).
    No filtra por plan: son las victorias de toda su vida en la plataforma.
    """
    row = db.session.execute(
        text(
            """
            SELECT COUNT(DISTINCT g.id)
            FROM public.game_numbers gn
            JOIN public.games g ON g.id = gn.game_id
            WHERE gn.taken_by = :uid
              AND g.winning_number IS NOT NULL
              AND gn.number = g.winning_number
            """
        ),
        {"uid": int(user_id)},
    ).scalar()
    gold_wins = db.session.execute(text("""
        SELECT COUNT(DISTINCT g.id)
        FROM gold_tickets t
        JOIN gold_games g ON g.id = t.game_id
        WHERE t.user_id = :uid AND t.status = 'approved'
          AND (g.winning_number = ANY(t.numbers)
               OR g.winning_number2 = ANY(t.numbers)
               OR g.winning_number3 = ANY(t.numbers))
    """), {"uid": int(user_id)}).scalar()
    return int(row or 0) + int(gold_wins or 0)
