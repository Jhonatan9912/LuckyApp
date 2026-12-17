# app/services/admin/games_service.py
import threading
from flask import current_app
from typing import Any, Dict, List, Optional
from app.services.notify.push_sender import send_bulk_push

# ---------- helpers ----------
def time_text(value) -> str:
    """'19:00' (o un time) → '7:00 p. m.'; así lo lee el jugador."""
    parts = str(value or "").split(":")
    if len(parts) < 2 or not parts[0].isdigit():
        return str(value or "")
    hour = int(parts[0])
    return f"{hour % 12 or 12}:{parts[1][:2]} {'a. m.' if hour < 12 else 'p. m.'}"

def _fetch_all_dicts(cur) -> List[dict]:
    cols = [c[0] for c in cur.description]
    return [dict(zip(cols, row)) for row in cur.fetchall()]

def _fetch_one_dict(cur) -> Optional[dict]:
    row = cur.fetchone()
    if not row:
        return None
    cols = [c[0] for c in cur.description]
    return dict(zip(cols, row))

_SQL_ONE_GAME = """
SELECT
  g.id                                                     AS id,
  COALESCE(l.name, g.lottery_name)                         AS lottery_name,
  COALESCE(to_char(g.scheduled_date, 'YYYY-MM-DD'), '')    AS played_date,
  COALESCE(to_char(g.scheduled_time, 'HH24:MI'), '')       AS played_time,
  (SELECT COUNT(DISTINCT gn.taken_by)
   FROM public.game_numbers gn
   WHERE gn.game_id = g.id)                                AS players_count,
  g.winning_number                                         AS winning_number,
  g.state_id                                               AS state_id,
  g.digits                                                 AS digits
FROM public.games g
LEFT JOIN public.lotteries l ON l.id = g.lottery_id
WHERE g.id = %(id)s
"""


_SQL_LOCKED_BY_TIME_AND_WINNER = """
SELECT
  (g.winning_number IS NOT NULL) AND
  (
    COALESCE(
      g.scheduled_date::timestamp + COALESCE(g.scheduled_time, '00:00'::time),
      (g.played_at AT TIME ZONE 'UTC') AT TIME ZONE 'America/Bogota'
    ) < (NOW() AT TIME ZONE 'America/Bogota')
  ) AS locked
FROM public.games g
WHERE g.id = %(id)s
FOR UPDATE
"""

# Llegó la hora del sorteo (hora de Colombia). Igual que en reservas y jugadores:
# con fecha y sin hora, cierra al terminar ese día.
_SQL_DRAW_PASSED_OR_WON = """
SELECT g.winning_number IS NOT NULL OR COALESCE(
    g.scheduled_date + COALESCE(g.scheduled_time, TIME '23:59:59')
        <= (NOW() AT TIME ZONE 'America/Bogota'), FALSE),
  EXISTS (SELECT 1 FROM public.game_numbers n WHERE n.game_id = g.id)
FROM public.games g
WHERE g.id = %(id)s
FOR UPDATE
"""

LOCKED_MESSAGE = ("Ya llegó la hora del sorteo: el juego no se puede reprogramar "
                  "ni eliminar. Solo puedes publicar el ganador.")
PAST_MESSAGE = "La fecha y hora del sorteo deben ser posteriores a este momento."

# ---------- listados ----------
SQL_LIST_NOQ = """
SELECT
  g.id                                                     AS id,
  COALESCE(l.name, g.lottery_name)                         AS lottery_name,
  COALESCE(to_char(g.scheduled_date, 'YYYY-MM-DD'), '')    AS played_date,
  COALESCE(to_char(g.scheduled_time, 'HH24:MI'), '')       AS played_time,
  COUNT(DISTINCT gn.taken_by)                              AS players_count,
  MAX(g.winning_number)                                    AS winning_number,
  MAX(g.state_id)                                          AS state_id,
  g.digits                                                 AS digits
FROM public.games g
LEFT JOIN public.lotteries     l  ON l.id = g.lottery_id
LEFT JOIN public.game_numbers  gn ON gn.game_id = g.id
GROUP BY
  g.id,
  COALESCE(l.name, g.lottery_name),
  g.scheduled_date,
  g.scheduled_time,
  g.digits
ORDER BY COALESCE(
           g.scheduled_date::timestamp
           + COALESCE(g.scheduled_time, '00:00'::time),
           g.played_at
         ) DESC
LIMIT %(limit)s OFFSET %(offset)s
"""


SQL_COUNT_NOQ = """
SELECT COUNT(*) AS total
FROM (
  SELECT g.id
  FROM public.games g
  GROUP BY g.id
) t
"""

SQL_LIST_Q = """
SELECT
  g.id                                                     AS id,
  COALESCE(l.name, g.lottery_name)                         AS lottery_name,
  COALESCE(to_char(g.scheduled_date, 'YYYY-MM-DD'), '')    AS played_date,
  COALESCE(to_char(g.scheduled_time, 'HH24:MI'), '')       AS played_time,
  COUNT(DISTINCT gn.taken_by)                              AS players_count,
  MAX(g.winning_number)                                    AS winning_number,
  MAX(g.state_id)                                          AS state_id,
  g.digits                                                 AS digits
FROM public.games g
LEFT JOIN public.lotteries     l  ON l.id = g.lottery_id
LEFT JOIN public.game_numbers  gn ON gn.game_id = g.id
WHERE CAST(g.id AS TEXT) ILIKE %(like)s
   OR COALESCE(l.name, g.lottery_name) ILIKE %(like)s
   OR EXISTS (
       SELECT 1
       FROM public.game_numbers gn2
       WHERE gn2.game_id = g.id
         AND CAST(gn2.number AS TEXT) ILIKE %(like)s
   )
GROUP BY
  g.id,
  COALESCE(l.name, g.lottery_name),
  g.scheduled_date,
  g.scheduled_time,
  g.digits
ORDER BY COALESCE(
           g.scheduled_date::timestamp
           + COALESCE(g.scheduled_time, '00:00'::time),
           g.played_at
         ) DESC
LIMIT %(limit)s OFFSET %(offset)s
"""


SQL_COUNT_Q = """
SELECT COUNT(*) AS total
FROM (
  SELECT g.id
  FROM public.games g
  LEFT JOIN public.lotteries l ON l.id = g.lottery_id
  WHERE CAST(g.id AS TEXT) ILIKE %(like)s
     OR COALESCE(l.name, g.lottery_name) ILIKE %(like)s
     OR EXISTS (
         SELECT 1
         FROM public.game_numbers gn2
         WHERE gn2.game_id = g.id
           AND CAST(gn2.number AS TEXT) ILIKE %(like)s
     )
  GROUP BY g.id
) t
"""

def list_games(conn, q: str, page: int, per_page: int) -> Dict[str, Any]:
    """Lista juegos con cantidad de jugadores por juego."""
    page = max(page, 1)
    per_page = min(max(per_page, 1), 200)
    offset = (page - 1) * per_page

    with conn.cursor() as cur:
        if q:
            params = {"like": f"%{q}%", "limit": per_page, "offset": offset}
            cur.execute(SQL_LIST_Q, params)
            items = _fetch_all_dicts(cur)

            cur.execute(SQL_COUNT_Q, params)
            total = cur.fetchone()[0]
        else:
            params = {"limit": per_page, "offset": offset}
            cur.execute(SQL_LIST_NOQ, params)
            items = _fetch_all_dicts(cur)

            cur.execute(SQL_COUNT_NOQ)
            total = cur.fetchone()[0]

    return {
        "items": items,
        "page": page,
        "per_page": per_page,
        "total": int(total or 0),
    }

# ---------- loterías para el select ----------
def list_lotteries(conn) -> List[Dict[str, Any]]:
    with conn.cursor() as cur:
        cur.execute("""
            SELECT id, name
            FROM public.lotteries
            ORDER BY name ASC
        """)
        return _fetch_all_dicts(cur)

def update_game(conn, game_id: int,
                lottery_id: Optional[int],
                scheduled_date: Optional[str],
                scheduled_time: Optional[str],
                winning_number: Optional[int] = None,
                lottery_name: Optional[str] = None) -> Optional[Dict[str, Any]]:
    
        # --- variables temporales para push post-commit ---
    tokens_to_push = []
    push_title = None
    push_body = None
    push_data = None

    with conn.cursor() as cur:
        # 1) Leer y BLOQUEAR solo la fila de games (sin LEFT JOIN)
        cur.execute("""
            SELECT id, lottery_id, lottery_name, scheduled_date, scheduled_time, winning_number
            FROM public.games
            WHERE id = %(id)s
            FOR UPDATE
        """, {"id": game_id})
        row = cur.fetchone()
        if not row:
            conn.rollback()
            return None

        old_lottery_id   = row[1]
        old_lottery_name = row[2]
        old_date         = row[3]
        old_time         = row[4]
        old_winner       = row[5]

        # 2) Chequear bloqueo por (ganador ya fijado) + (fecha/hora pasada)
        cur.execute(_SQL_LOCKED_BY_TIME_AND_WINNER, {"id": game_id})
        locked = bool(cur.fetchone()[0])
        if locked:
            conn.rollback()
            raise ValueError("GAME_LOCKED")

        # 3) Nuevos valores efectivos (si no mandan, conservar)
        # lottery_name personalizado tiene prioridad sobre lottery_id del catálogo
        if lottery_name:
            new_lottery_id   = None
            new_lottery_name = lottery_name
        elif lottery_id is not None:
            new_lottery_id   = lottery_id
            new_lottery_name = None
        else:
            new_lottery_id   = old_lottery_id
            new_lottery_name = old_lottery_name
        new_date   = scheduled_date if scheduled_date is not None else old_date
        new_time   = scheduled_time if scheduled_time is not None else old_time
        new_winner = winning_number if winning_number is not None else old_winner

        def _day(v):
            return str(v or "")[:10]

        def _hour(v):
            parts = str(v or "").split(":")
            return f"{int(parts[0]):02d}:{parts[1][:2]}" if len(parts) > 1 else ""

        moved = _day(new_date) != _day(old_date) or _hour(new_time) != _hour(old_time)
        rescheduled = (moved or new_lottery_id != old_lottery_id
                       or new_lottery_name != old_lottery_name)
        if rescheduled:
            # Después de la hora del sorteo no se cambia nada de la programación
            cur.execute(_SQL_DRAW_PASSED_OR_WON, {"id": game_id})
            if cur.fetchone()[0]:
                conn.rollback()
                raise ValueError("GAME_LOCKED")
        if moved and new_date is not None:
            # Una hora ya pasada dejaría el juego cerrado sin poder corregirlo
            cur.execute("""
                SELECT %(d)s::date + COALESCE(%(t)s::time, TIME '23:59:59')
                       <= (NOW() AT TIME ZONE 'America/Bogota')
            """, {"d": new_date, "t": new_time})
            if cur.fetchone()[0]:
                conn.rollback()
                raise ValueError("SCHEDULE_IN_PAST")

        # 4) Actualizar
        cur.execute("""
            UPDATE public.games
            SET lottery_id     = %(lottery_id)s,
                lottery_name   = %(lottery_name)s,
                scheduled_date = %(scheduled_date)s,
                scheduled_time = %(scheduled_time)s,
                winning_number = %(winning_number)s
            WHERE id = %(id)s
        """, {
            "lottery_id": new_lottery_id,
            "lottery_name": new_lottery_name,
            "scheduled_date": new_date,
            "scheduled_time": new_time,
            "winning_number": new_winner,
            "id": game_id,
        })

        # 5) Si cambió Lotería/Fecha/Hora y hay fecha+hora -> notificar jugadores
        schedule_changed = (
            new_lottery_id != old_lottery_id or
            new_lottery_name != old_lottery_name or
            new_date != old_date or
            new_time != old_time
        )
        if schedule_changed and new_date is not None and new_time is not None:
            cur.execute("""
                INSERT INTO public.notifications (user_id, title, body, data)
                SELECT DISTINCT
                       gn.taken_by AS user_id,
                       CONCAT('Juego #', g.id, ' programado') AS title,
                       CONCAT(
                           'El administrador ha indicado que se jugará con la lotería ',
                           COALESCE(l.name, g.lottery_name),
                           ' el ', to_char(%(d)s::date, 'YYYY-MM-DD'),
                           ' a las ', to_char(%(t)s::time, 'FMHH12:MI') || CASE WHEN EXTRACT(HOUR FROM %(t)s::time) < 12 THEN ' a. m.' ELSE ' p. m.' END
                       ) AS body,
                       jsonb_build_object(
                           'type', 'schedule_set',
                           'game_id', g.id,
                           'lottery', COALESCE(l.name, g.lottery_name),
                           'date', to_char(%(d)s::date, 'YYYY-MM-DD'),
                           'time', to_char(%(t)s::time, 'HH24:MI')
                       ) AS data
                FROM public.games g
                LEFT JOIN public.lotteries l ON l.id = g.lottery_id
                JOIN public.game_numbers gn ON gn.game_id = g.id
                WHERE g.id = %(id)s
                  AND gn.taken_by IS NOT NULL
            """, {"id": game_id, "d": new_date, "t": new_time})

            # --- construir FCM push: tokens + payload (no enviar aún) ---
            # 1) nombre de lotería (resuelto como en el INSERT)
            cur.execute("""
                SELECT COALESCE(l.name, g.lottery_name) AS lottery_name
                FROM public.games g
                LEFT JOIN public.lotteries l ON l.id = g.lottery_id
                WHERE g.id = %(id)s
            """, {"id": game_id})
            row_ln = cur.fetchone()
            lottery_name = row_ln[0] if row_ln else ""

            # 2) user_ids destinatarios (quienes jugaron este game_id)
            cur.execute("""
                SELECT DISTINCT gn.taken_by
                FROM public.game_numbers gn
                WHERE gn.game_id = %(id)s AND gn.taken_by IS NOT NULL
            """, {"id": game_id})
            urows = cur.fetchall()
            user_ids = [int(r[0]) for r in urows] if urows else []

            # 3) tokens
            tokens_to_push = []
            if user_ids:
                cur.execute("""
                    SELECT device_token
                    FROM device_tokens
                    WHERE user_id = ANY(%(uids)s) AND COALESCE(revoked, FALSE) = FALSE
                """, {"uids": user_ids})
                trows = cur.fetchall()
                tokens_to_push = [str(r[0]) for r in trows if r and r[0]]

            # 4) payload del push (title/body/data)
            push_title = f"Juego #{game_id} programado"
            push_body = f"{lottery_name} · {new_date} {time_text(new_time)}"
            push_data = {
                "type": "schedule_set",
                "screen": "game_detail",     # ajusta si tu app espera otro nombre
                "game_id": game_id,
                "lottery": lottery_name or "",
                "date": new_date,
                "time": new_time,
            }

        # 6) Devolver el juego actualizado
        cur.execute(_SQL_ONE_GAME, {"id": game_id})
        item = _fetch_one_dict(cur)

    conn.commit()

    # --- envío FCM fuera de la transacción ---
    try:
        if tokens_to_push and push_title and push_body:
            send_bulk_push(tokens_to_push, push_title, push_body, data=push_data)
    except Exception:
        # no romper la respuesta si FCM falla
        pass

    return item

def set_winning_number(conn, game_id: int, winning_number: int, admin_user_id: int) -> Optional[Dict[str, Any]]:
    """
    Fija el número ganador del juego y notifica a los jugadores.

    - Valida el rango según games.digits:
        digits = 3 -> 000..999
        digits = 4 -> 0000..9999
    - Si el juego no existe o el número está fuera de rango, devuelve None.
    - Actualiza games.winning_number y state_id = 2 (Finalizado).
    - Inserta notificaciones a todos los taken_by del juego.
    - Crea, si hace falta, un nuevo juego ABIERTO con los mismos dígitos.
    - Devuelve el juego actualizado para el frontend.
    """
    with conn.cursor() as cur:
        # 1) Tomar lock de la fila y leer digits
        cur.execute(
            """
            SELECT id, digits, lottery_id
            FROM public.games
            WHERE id = %(gid)s
            FOR UPDATE
            """,
            {"gid": game_id},
        )
        row = cur.fetchone()
        if not row:
            conn.rollback()
            return None

        _game_id, digits, lottery_id = row[0], row[1], row[2]

        # ---------- NUEVO BLOQUE DE NORMALIZACIÓN DE DIGITS ----------
        # Si digits viene NULL en la BD, tratamos de inferirlo por el número ganador.
        if digits is None:
            # Largo del número ganador, por ejemplo 9805 -> 4, 31407 -> 5
            inferred = len(str(winning_number))
            # Aceptamos 3, 4 o 5 (Quinta)
            if inferred in (3, 4, 5):
                digits = inferred
            else:
                digits = 3

        else:
            try:
                digits = int(digits)
            except (TypeError, ValueError):
                digits = 3

        # Aseguramos rango razonable (1 a 6 dígitos, pero tú solo usas 3 o 4)
        if digits < 1 or digits > 6:
            digits = 3
        # ---------- FIN BLOQUE NUEVO ----------

        # 2) Validar rango según digits
        max_val = (10 ** digits) - 1
        if winning_number < 0 or winning_number > max_val:
            # Número incompatible con la cantidad de dígitos del juego
            conn.rollback()
            return None

        # 3) Guardar ganador y marcar juego como finalizado (state_id = 2)
        #    👇 EXTRA: si digits estaba NULL antes, lo dejamos persistido
        cur.execute(
            """
            UPDATE public.games
            SET winning_number = %(num)s,
                state_id       = 2,
                digits         = %(digits)s
            WHERE id = %(gid)s
            """,
            {"gid": game_id, "num": winning_number, "digits": digits},
        )
        # 4) Crear, si hace falta, un juego nuevo ABIERTO con los mismos dígitos.
        #
        #    Regla NUEVA: para cada valor de 'digits' (3 o 4) queremos
        #    tener al menos UN juego ABIERTO, sin importar la lotería.
        #    Si ya existe uno ABIERTO con esos dígitos, NO creamos otro.
        cur.execute(
            """
            SELECT 1
            FROM public.games g
            WHERE
                g.digits = %(digits)s
                AND g.state_id = 1     -- ABIERTO
            LIMIT 1
            """,
            {"digits": digits},
        )
        exists_open = cur.fetchone() is not None

        if not exists_open:
            # Creamos un nuevo juego:
            # - mismos dígitos
            # - mismo lottery_id (si quieres puedes dejarlo en NULL
            #   al insertar si no te interesa la lotería)
            cur.execute(
                """
                INSERT INTO public.games (state_id, digits, lottery_id, played_at)
                VALUES (1, %(digits)s, %(lottery_id)s, NOW())
                """,
                {"digits": digits, "lottery_id": lottery_id},
            )


        # 5) Notificar a todos los jugadores de ese juego
        cur.execute(
            """
            INSERT INTO public.notifications (user_id, title, body, data)
            SELECT DISTINCT
                   gn.taken_by AS user_id,
                   CONCAT('Resultado del juego #', g.id) AS title,
                   CONCAT(
                        'El número ganador es ',
                        CASE
                        WHEN COALESCE(g.digits, 3) = 5 THEN
                            -- 1234-5
                            LEFT(LPAD(%(num)s::text, 5, '0'), 4) || '-' || RIGHT(LPAD(%(num)s::text, 5, '0'), 1)
                        ELSE
                            -- 3 o 4 normal
                            LPAD(%(num)s::text, COALESCE(g.digits, 3), '0')
                        END
                    ) AS body,

                   jsonb_build_object(
                       'type', 'winner_announced',
                       'game_id', g.id,
                       -- número ganador ya con ceros a la izquierda
'winning_number', %(num)s,


                       -- mandamos también los dígitos del juego
                       'digits', COALESCE(g.digits, 3),
                       'played_at', to_char(
                            COALESCE(
                                g.scheduled_date::timestamp
                                + COALESCE(g.scheduled_time, '00:00'::time),
                                g.played_at
                            ),
                            'YYYY-MM-DD"T"HH24:MI:SSOF'
                       )
                   ) AS data
            FROM public.game_numbers gn
            JOIN public.games g ON g.id = gn.game_id
            WHERE gn.game_id = %(gid)s
              AND gn.taken_by IS NOT NULL
              AND gn.taken_by NOT IN (
                  SELECT w.taken_by FROM public.game_numbers w
                  WHERE w.game_id = %(gid)s AND w.number = %(num)s
                    AND w.taken_by IS NOT NULL
              )
            """,
            {"gid": game_id, "num": winning_number},
        )

        # 5.1) Aviso especial para quien ganó
        cur.execute(
            """
            INSERT INTO public.notifications (user_id, title, body, data)
            SELECT DISTINCT
                   gn.taken_by,
                   CONCAT('¡Eres el ganador del juego #', g.id, '!'),
                   CONCAT(
                       '¡Felicidades! Ganaste con el número ',
                       CASE
                       WHEN COALESCE(g.digits, 3) = 5 THEN
                           LEFT(LPAD(%(num)s::text, 5, '0'), 4) || '-' || RIGHT(LPAD(%(num)s::text, 5, '0'), 1)
                       ELSE
                           LPAD(%(num)s::text, COALESCE(g.digits, 3), '0')
                       END
                   ),
                   jsonb_build_object(
                       'type', 'you_won',
                       'game_id', g.id,
                       'winning_number', %(num)s,
                       'digits', COALESCE(g.digits, 3)
                   )
            FROM public.game_numbers gn
            JOIN public.games g ON g.id = gn.game_id
            WHERE gn.game_id = %(gid)s
              AND gn.number = %(num)s
              AND gn.taken_by IS NOT NULL
            """,
            {"gid": game_id, "num": winning_number},
        )

        # 5.2) Textos y celulares para el aviso push (se envía tras el commit)
        pushes = _winner_pushes(cur, game_id, winning_number, digits)

        # 6) Devolver el juego actualizado
        cur.execute(_SQL_ONE_GAME, {"id": game_id})
        item = _fetch_one_dict(cur)

    conn.commit()
    _send_pushes_in_background(pushes)
    return item


def _winner_pushes(cur, game_id: int, winning_number: int, digits: int) -> list:
    """[(tokens, título, texto, data)] para ganadores y demás participantes."""
    shown = str(winning_number).zfill(digits)
    if digits == 5:
        shown = f"{shown[:4]}-{shown[4]}"

    cur.execute("""
        SELECT dt.device_token,
               BOOL_OR(gn.number = %(num)s) AS won
        FROM public.game_numbers gn
        JOIN device_tokens dt ON dt.user_id = gn.taken_by
        WHERE gn.game_id = %(gid)s AND COALESCE(dt.revoked, FALSE) = FALSE
        GROUP BY dt.device_token
    """, {"gid": game_id, "num": winning_number})
    rows = cur.fetchall()

    data = {"game_id": str(game_id), "winning_number": str(winning_number),
            "digits": str(digits)}
    pushes = []
    winners = [str(r[0]) for r in rows if r[1]]
    others = [str(r[0]) for r in rows if not r[1]]
    if winners:
        pushes.append((winners, "🏆 ¡Eres el ganador!",
                       f"Ganaste el juego #{game_id} con el número {shown}",
                       {**data, "type": "you_won"}))
    if others:
        pushes.append((others, f"Resultado del juego #{game_id}",
                       f"El número ganador es {shown}",
                       {**data, "type": "winner_announced"}))
    return pushes


def _send_pushes_in_background(pushes: list) -> None:
    """Enviar uno a uno tarda: el administrador no debe esperar."""
    if not pushes:
        return
    app = current_app._get_current_object()

    def _send():
        with app.app_context():
            for tokens, title, body, data in pushes:
                try:
                    send_bulk_push(tokens, title, body, data=data)
                except Exception:
                    app.logger.exception("winner push failed")

    threading.Thread(target=_send, daemon=True).start()


# ---------- eliminar ----------
def delete_game(conn, game_id: int) -> int:
    with conn.cursor() as cur:
        # Con jugadores y la hora cumplida (o ganador) el juego se conserva
        cur.execute(_SQL_DRAW_PASSED_OR_WON, {"id": game_id})
        row = cur.fetchone()
        if row and row[0] and row[1]:
            conn.rollback()
            raise ValueError("GAME_LOCKED")
        cur.execute("DELETE FROM public.games WHERE id = %(id)s", {"id": game_id})
        deleted = cur.rowcount
    conn.commit()
    return deleted

def peek_latest_schedule_notice(conn, user_id: int) -> Optional[Dict[str, Any]]:
    """
    Devuelve la última notificación 'schedule_set' NO leída del usuario.
    NO la marca como leída. Retorna None si no hay nada.
    """
    with conn.cursor() as cur:
        cur.execute("""
            SELECT id, title, body, data::json
            FROM public.notifications
            WHERE user_id = %(uid)s
              AND read_at IS NULL
              AND COALESCE(data->>'type','') = 'schedule_set'
            ORDER BY created_at DESC
            LIMIT 1
        """, {"uid": user_id})
        row = cur.fetchone()

    # No commit: solo lectura
    if not row:
        return None

    return {"id": row[0], "title": row[1], "body": row[2], "data": row[3]}

def mark_notifications_read(conn, user_id: int, ids: List[int]) -> int:
    """
    Marca como leídas (read_at = NOW()) las notificaciones del usuario cuyos IDs se pasen.
    Devuelve cuántas filas se actualizaron.
    """
    if not ids:
        return 0

    with conn.cursor() as cur:
        cur.execute("""
            UPDATE public.notifications
               SET read_at = NOW()
             WHERE user_id = %(uid)s
               AND id = ANY(%(ids)s)
               AND read_at IS NULL
        """, {"uid": user_id, "ids": ids})
        updated = cur.rowcount

    conn.commit()
    return updated
