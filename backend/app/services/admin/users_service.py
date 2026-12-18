# app/services/admin/users_service.py
from typing import Optional, Dict, Any
from sqlalchemy.exc import IntegrityError, ProgrammingError
from app.models.user import User
from app.services.account.account_service import deactivate_user
from sqlalchemy import text, bindparam, Integer, String
from app.db.database import db

class UserHasActiveGames(Exception):
    """Tiene algo en curso; el mensaje explica qué."""


# Victorias del usuario: juegos con número ganador que coincide con uno de
# los números que reservó (misma regla que count_user_wins / el historial).
_WINS_SQL = """((
                SELECT COUNT(DISTINCT gw.id)::int
                FROM public.game_numbers gnw
                JOIN public.games gw ON gw.id = gnw.game_id
                WHERE gnw.taken_by = u.id
                  AND gw.winning_number IS NOT NULL
                  AND gnw.number = gw.winning_number
                ) + (
                SELECT COUNT(DISTINCT gg.id)::int
                FROM public.gold_tickets gt
                JOIN public.gold_games gg ON gg.id = gt.game_id
                WHERE gt.user_id = u.id AND gt.status = 'approved'
                  AND (gg.winning_number = ANY(gt.numbers)
                       OR gg.winning_number2 = ANY(gt.numbers)
                       OR gg.winning_number3 = ANY(gt.numbers))
                ))"""

def list_users(q: Optional[str] = None, page: int = 1, per_page: int = 50) -> Dict[str, Any]:
    page = max(1, int(page or 1))
    per_page = max(1, min(500, int(per_page or 50)))
    offset = (page - 1) * per_page
    q_norm = q.strip() if q and q.strip() else None

    def _query_with_subs(where_sql: str = "", params: Dict[str, Any] = {}):
        sql = f"""
                SELECT
                u.id,
                u.name,
                u.phone,
                u.public_code,
                u.role_id,
                COALESCE(r.role_name, 'Desconocido') AS role,

                -- clientes sin registrar y, si ya crearon cuenta, cuál es
                u.is_guest,
                u.admin_note,
                acc.id                              AS match_user_id,
                acc.name                            AS match_user_name,

                -- datos crudos de suscripción (última fila por usuario)
                sub.entitlement                     AS subscription_entitlement,
                UPPER(COALESCE(sub.status,'NONE'))  AS subscription_status,
                -- is_active se recalcula en tiempo real para no depender de la columna desactualizada
                CASE
                    WHEN sub.is_premium IS TRUE
                     AND sub.expires_at IS NOT NULL
                     AND sub.expires_at > NOW()
                    THEN TRUE ELSE FALSE
                END AS subscription_is_active,
                sub.expires_at                      AS subscription_expires_at,
                sub.last_product_id                 AS subscription_product_id,

                -- quién lo refirió (primer referidor registrado)
                refby.name                          AS referred_by_name,
                refby.public_code                   AS referred_by_code,

                -- etiqueta amigable que espera el front (campo "subscription")
                CASE
                    WHEN sub.entitlement IS NULL THEN 'Sin suscripción'
                    WHEN sub.is_premium IS TRUE
                     AND sub.expires_at IS NOT NULL
                     AND sub.expires_at > NOW()
                    THEN 'PRO (vence ' || TO_CHAR(sub.expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD') || ')'
                    WHEN sub.expires_at IS NOT NULL AND sub.expires_at <= NOW()
                    THEN 'VENCIDA (' || TO_CHAR(sub.expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD') || ')'
                    ELSE
                    UPPER(COALESCE(sub.status,'NONE'))
                    || COALESCE(' (vence ' || TO_CHAR(sub.expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD') || ')','')
                END AS subscription,

                {_WINS_SQL} AS wins

                FROM users u
                LEFT JOIN public.roles r ON r.id = u.role_id
                LEFT JOIN LATERAL (
                SELECT s.entitlement, s.status, s.is_premium, s.expires_at, s.last_product_id
                FROM public.user_subscriptions s
                WHERE s.user_id = u.id
                ORDER BY COALESCE(s.expires_at, s.updated_at, s.created_at) DESC NULLS LAST
                LIMIT 1
                ) sub ON TRUE
                LEFT JOIN LATERAL (
                SELECT ru.name, ru.public_code
                FROM public.referrals rf
                JOIN users ru ON ru.id = rf.referrer_user_id
                WHERE rf.referred_user_id = u.id
                ORDER BY rf.id ASC
                LIMIT 1
                ) refby ON TRUE
                LEFT JOIN users acc ON u.is_guest AND acc.phone = u.phone
                    AND NOT acc.is_guest AND acc.deleted_at IS NULL
        {where_sql}
        ORDER BY u.id DESC
        OFFSET :offset
        LIMIT :limit
        """
        stmt = text(sql).bindparams(
            *( [bindparam("q_like", type_=String)] if ":q_like" in sql else [] ),
            bindparam("offset", type_=Integer),
            bindparam("limit", type_=Integer),
        )
        rows = db.session.execute(
            stmt, {**params, "offset": (page - 1) * per_page, "limit": per_page}
        ).mappings().all()

        total_sql = """
        SELECT COUNT(*)::bigint
        FROM users u
        LEFT JOIN public.roles r ON r.id = u.role_id
        {where_sql}
        """.format(where_sql=where_sql.replace(
            "OFFSET :offset\n          LIMIT :limit", ""))

        total_stmt = text(total_sql).bindparams(
            *( [bindparam("q_like", type_=String)] if ":q_like" in where_sql else [] )
        )
        total = db.session.execute(total_stmt, params).scalar() or 0

        return rows, total

    # --- Fallback si (en otro entorno) la tabla no existe ---
    def _query_without_subs(where_sql: str = "", params: Dict[str, Any] = {}):
        sql = f"""
          SELECT
            u.id,
            u.name,
            u.phone,
            u.public_code,
            u.role_id,
            COALESCE(r.role_name, 'Desconocido') AS role,

            NULL::text        AS subscription_entitlement,
            'NONE'::text      AS subscription_status,
            FALSE::boolean    AS subscription_is_active,
            NULL::timestamptz AS subscription_expires_at,
            NULL::text        AS subscription_product_id,
            NULL::text        AS referred_by_name,
            NULL::text        AS referred_by_code,
            u.is_guest,
            u.admin_note,
            NULL::int         AS match_user_id,
            NULL::text        AS match_user_name,
            'FREE'::text      AS subscription_label,
            {_WINS_SQL} AS wins

          FROM users u
          LEFT JOIN public.roles r ON r.id = u.role_id
          {where_sql}
          ORDER BY u.id DESC
          OFFSET :offset
          LIMIT :limit
        """
        stmt = text(sql).bindparams(
            *( [bindparam("q_like", type_=String)] if ":q_like" in sql else [] ),
            bindparam("offset", type_=Integer),
            bindparam("limit", type_=Integer),
        )
        rows = db.session.execute(
            stmt, {**params, "offset": (page - 1) * per_page, "limit": per_page}
        ).mappings().all()
        total = db.session.execute(text("""
          SELECT COUNT(*)::bigint
          FROM users u
          LEFT JOIN public.roles r ON r.id = u.role_id
          {where_sql}
        """.format(where_sql=where_sql.replace(
            "OFFSET :offset\n          LIMIT :limit", ""))).bindparams(
            *( [bindparam("q_like", type_=String)] if ":q_like" in where_sql else [] )
        ), params).scalar() or 0
        return rows, total

    # WHERE
    if not q_norm:
        where_sql, params = "WHERE u.deleted_at IS NULL", {}
    else:
        where_sql, params = """
          WHERE u.deleted_at IS NULL AND (u.name ILIKE :q_like
             OR  u.phone ILIKE :q_like
             OR  u.public_code ILIKE :q_like
             OR  r.role_name ILIKE :q_like)
        """, {"q_like": f"%{q_norm}%"}

    # Ejecuta con JOIN real; si falla por UndefinedTable, cae al fallback
    try:
        rows, total = _query_with_subs(where_sql, params)
    except Exception as e:
        if "UndefinedTable" in str(type(e)) or "relation" in str(e).lower():
            rows, total = _query_without_subs(where_sql, params)
        else:
            raise

    items = [dict(r) for r in rows]
    return {"items": items, "page": page, "per_page": per_page, "total": int(total)}

def update_user_role(user_id: int, new_role_id: int) -> Dict[str, Any]:
    try:
        role_row = db.session.execute(
            text("SELECT id, role_name FROM public.roles WHERE id = :rid")
            .bindparams(bindparam("rid", type_=Integer)),
            {"rid": new_role_id}
        ).mappings().first()
        if role_row is None:
            raise ValueError("El rol especificado no existe.")

        updated = db.session.execute(
            text("""
                UPDATE users
                   SET role_id = :rid
                 WHERE id = :uid
             RETURNING id, name, phone, public_code, role_id
            """).bindparams(
                bindparam("rid", type_=Integer),
                bindparam("uid", type_=Integer),
            ),
            {"uid": user_id, "rid": new_role_id}
        ).mappings().first()

        if updated is None:
            db.session.rollback()
            raise ValueError("Usuario no encontrado.")

        db.session.commit()
        return {
            "id": updated["id"],
            "name": updated["name"],
            "phone": updated["phone"],
            "public_code": updated["public_code"],
            "role_id": updated["role_id"],
            "role": role_row["role_name"] or "Desconocido",
        }
    except ValueError:
        raise
    except Exception as e:
        db.session.rollback()
        raise RuntimeError(f"Error al actualizar rol: {e}") from e

def _scalar_or(sql: str, uid: int, default=0):
    """Consulta que tolera que la tabla no exista en este entorno."""
    try:
        with db.session.begin_nested():
            return db.session.execute(text(sql), {"uid": uid}).scalar() or default
    except ProgrammingError:
        return default


def _delete_blockers(uid: int) -> list[str]:
    """Lo único que impide eliminar: juegos sin ganador y dinero por pagar."""
    reasons = []
    games = db.session.execute(text("""
        SELECT DISTINCT g.id, COALESCE(g.digits, 3) AS digits
        FROM games g
        JOIN game_numbers gn ON gn.game_id = g.id
        WHERE gn.taken_by = :uid AND g.winning_number IS NULL
        ORDER BY g.id
    """), {"uid": uid}).fetchall()
    names = [f"Juego #{g} ({'quinta' if d == 5 else f'{d} cifras'})" for g, d in games]

    gold = db.session.execute(text("""
        SELECT DISTINCT g.id FROM gold_tickets t
        JOIN gold_games g ON g.id = t.game_id
        WHERE t.user_id = :uid AND t.status <> 'rejected'
          AND g.winning_number IS NULL
        ORDER BY g.id
    """), {"uid": uid}).scalars().all()
    names += [f"Gold #{g}" for g in gold]

    if names:
        reasons.append("tiene números en juegos que aún no tienen ganador: "
                       + ", ".join(names))
    if _scalar_or("""
        SELECT 1 FROM referral_commissions
        WHERE referrer_user_id = :uid
          AND status IN ('available', 'requested', 'pending', 'grace', 'hold',
                         'approved', 'accrued', 'in_withdrawal', 'in_use')
        LIMIT 1
    """, uid):
        reasons.append("tiene comisiones de referidos por pagar")
    return reasons


def _has_history(uid: int) -> bool:
    """Registros que hay que conservar: juegos, referidos o pagos."""
    queries = (
        "SELECT 1 FROM game_numbers WHERE taken_by = :uid LIMIT 1",
        "SELECT 1 FROM games WHERE user_id = :uid LIMIT 1",
        "SELECT 1 FROM gold_tickets WHERE user_id = :uid LIMIT 1",
        "SELECT 1 FROM referrals WHERE referrer_user_id = :uid "
        "OR referred_user_id = :uid LIMIT 1",
        "SELECT 1 FROM referral_commissions WHERE referrer_user_id = :uid LIMIT 1",
        "SELECT 1 FROM payout_requests WHERE user_id = :uid LIMIT 1",
    )
    return any(_scalar_or(q, uid) for q in queries)


def delete_user(user_id: int) -> bool:
    """
    Elimina un usuario. Sin historial se borra por completo; con historial se
    retira: desaparece y no puede entrar, pero los juegos cerrados conservan su
    nombre, código y números.
    """
    try:
        uid = int(user_id)
        user = db.session.get(User, uid)
        if user is None or user.deleted_at is not None:
            return False

        reasons = _delete_blockers(uid)
        if reasons:
            raise UserHasActiveGames(
                f"No se puede eliminar a {user.name} porque "
                + " y ".join(reasons) + ".")

        if not _has_history(uid):
            try:
                with db.session.begin_nested():
                    db.session.execute(
                        text("DELETE FROM users WHERE id = :uid"), {"uid": uid})
                db.session.commit()
                return True
            except IntegrityError:
                user = db.session.get(User, uid)  # otro registro lo referencia

        deactivate_user(user, keep_identity=True)
        return True
    except UserHasActiveGames:
        db.session.rollback()
        raise
    except Exception as e:
        db.session.rollback()
        raise RuntimeError(f"Error al eliminar usuario: {e}") from e
