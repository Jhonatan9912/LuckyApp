"""
Usar el saldo de comisiones para jugar.

El saldo son las comisiones 'available'. Lo gastado pasa a 'spent'; lo apartado
para una suscripción que el administrador aún no activa queda en 'in_use'.
Si una comisión se usa solo en parte, se divide en dos filas.
"""
import secrets
from typing import Any, Dict, List, Optional

from sqlalchemy import text

from app.db.database import db

MICROS = 1_000_000
# Suscripciones que se pueden pedir con saldo (las pruebas son gratis)
PLANS = {
    "cms_suscripcion": ("Starter · 2 cifras", 10_000),
    "cml_suscripcion": ("Lite · 3 cifras", 20_000),
    "cm_suscripcion": ("Completa · 4 cifras", 60_000),
    "cmu_suscripcion": ("Quinta · 5 cifras", 100_000),
}

_SCHEMA = (
    """
    CREATE TABLE IF NOT EXISTS balance_plan_requests (
        id            SERIAL PRIMARY KEY,
        user_id       INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        product_id    TEXT NOT NULL,
        amount_micros BIGINT NOT NULL,
        status        TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending', 'approved', 'rejected')),
        created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
        reviewed_at   TIMESTAMPTZ,
        reviewed_by   INTEGER
    )
    """,
    "CREATE UNIQUE INDEX IF NOT EXISTS uq_balance_one_pending "
    "ON balance_plan_requests (user_id) WHERE status = 'pending'",
    "ALTER TABLE referral_commissions "
    "ADD COLUMN IF NOT EXISTS balance_request_id INTEGER",
)


class BalanceError(Exception):
    def __init__(self, code: str, message: str, status: int = 409):
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status


def ensure_balance_schema(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                # Los workers arrancan a la vez: crean el esquema por turnos
                conn.execute(text("SELECT pg_advisory_xact_lock(7331)"))
                for sql in _SCHEMA:
                    conn.execute(text(sql))
        except Exception:
            app.logger.exception("ensure_balance_schema failed")


def money(cop: int) -> str:
    return "$" + f"{int(cop):,}".replace(",", ".")


def refresh() -> None:
    """Pasa a disponible lo que ya cumplió la retención. Hace commit."""
    from app.services.referrals.payouts_service import mature_commissions
    mature_commissions()


def available_cop(user_id: int) -> int:
    micros = db.session.execute(text("""
        SELECT COALESCE(SUM(commission_micros), 0) FROM referral_commissions
        WHERE referrer_user_id = :u AND status = 'available'
    """), {"u": user_id}).scalar()
    return int(micros or 0) // MICROS


def spend(user_id: int, cop: int, status: str = "spent",
          request_id: Optional[int] = None) -> None:
    """Descuenta `cop` del saldo, de lo más antiguo a lo más nuevo. Sin commit."""
    # Dos gastos a la vez del mismo usuario no pueden usar la misma plata
    db.session.execute(text("SELECT pg_advisory_xact_lock(7330, :u)"), {"u": user_id})
    rows = db.session.execute(text("""
        SELECT id, commission_micros FROM referral_commissions
        WHERE referrer_user_id = :u AND status = 'available'
          AND commission_micros > 0
        ORDER BY event_time, id
        FOR UPDATE
    """), {"u": user_id}).fetchall()
    left = int(cop) * MICROS
    if sum(int(r[1]) for r in rows) < left:
        raise BalanceError("NO_BALANCE", f"Tu saldo no alcanza para pagar {money(cop)}.")
    for commission_id, micros in rows:
        if left <= 0:
            break
        params = {"id": commission_id, "st": status, "rid": request_id}
        if int(micros) <= left:
            db.session.execute(text("""
                UPDATE referral_commissions
                SET status = :st, balance_request_id = :rid WHERE id = :id
            """), params)
        else:
            # La parte usada va en una fila aparte. Su token distinto evita que
            # un reembolso de la compra original la confunda con el saldo restante
            db.session.execute(text("""
                INSERT INTO referral_commissions (
                    referrer_user_id, referred_user_id, source, product_id,
                    purchase_token, order_id, event_time, amount_micros,
                    currency_code, percent, commission_micros, status,
                    balance_request_id)
                SELECT referrer_user_id, referred_user_id, source, product_id,
                       purchase_token || :suffix, order_id, event_time, 0,
                       currency_code, percent, :used, :st, :rid
                FROM referral_commissions WHERE id = :id
            """), {**params, "used": left,
                   "suffix": f"#uso-{secrets.token_hex(6)}"})
            db.session.execute(text("""
                UPDATE referral_commissions
                SET commission_micros = commission_micros - :used WHERE id = :id
            """), {"used": left, "id": commission_id})
        left -= int(micros)


def _has_active_plan(user_id: int) -> bool:
    return db.session.execute(text("""
        SELECT 1 FROM user_subscriptions
        WHERE user_id = :u AND is_premium IS TRUE AND expires_at > NOW()
    """), {"u": user_id}).first() is not None


def _request_json(r) -> Dict[str, Any]:
    return {
        "id": r["id"],
        "plan": PLANS.get(r["product_id"], (r["product_id"], 0))[0],
        "amount": int(r["amount_micros"]) // MICROS,
        "status": r["status"],
        "created_at": r["created_at"].isoformat(),
    }


def my_state(user_id: int) -> Dict[str, Any]:
    refresh()
    last = db.session.execute(text("""
        SELECT * FROM balance_plan_requests WHERE user_id = :u
        ORDER BY id DESC LIMIT 1
    """), {"u": user_id}).mappings().first()
    return {
        "available": available_cop(user_id),
        "active_plan": _has_active_plan(user_id),
        "plans": [{"id": k, "name": v[0], "price": v[1]} for k, v in PLANS.items()],
        "request": _request_json(last) if last else None,
    }


def request_plan(user_id: int, product_id: str) -> None:
    if product_id not in PLANS:
        raise BalanceError("INVALID", "Plan inválido.", 400)
    refresh()
    try:
        db.session.execute(text("SELECT pg_advisory_xact_lock(7330, :u)"), {"u": user_id})
        if _has_active_plan(user_id):
            raise BalanceError("ACTIVE_PLAN", "Ya tienes un plan activo. Podrás "
                               "pedir otro cuando venza.")
        if db.session.execute(text("""
                SELECT 1 FROM balance_plan_requests
                WHERE user_id = :u AND status = 'pending'
        """), {"u": user_id}).first():
            raise BalanceError("PENDING", "Ya tienes una solicitud esperando respuesta.")
        price = PLANS[product_id][1]
        rid = db.session.execute(text("""
            INSERT INTO balance_plan_requests (user_id, product_id, amount_micros)
            VALUES (:u, :p, :a) RETURNING id
        """), {"u": user_id, "p": product_id, "a": price * MICROS}).scalar()
        spend(user_id, price, "in_use", rid)
        db.session.commit()
    except Exception:
        db.session.rollback()
        raise


def list_requests() -> List[Dict[str, Any]]:
    rows = db.session.execute(text("""
        SELECT r.*, u.name, u.phone, u.public_code
        FROM balance_plan_requests r JOIN users u ON u.id = r.user_id
        WHERE r.status = 'pending'
        ORDER BY r.id
    """)).mappings().all()
    return [{**_request_json(r), "name": r["name"], "phone": r["phone"],
             "code": r["public_code"]} for r in rows]


def client_balances() -> Dict[str, Any]:
    """Comisión que cada persona tiene acumulada y todavía no ha cobrado."""
    refresh()
    rows = db.session.execute(text("""
        SELECT u.id, u.name, u.phone, u.public_code,
          COALESCE(SUM(c.commission_micros) FILTER (WHERE c.status = 'available'), 0) AS available,
          COALESCE(SUM(c.commission_micros) FILTER (WHERE c.status = 'pending'), 0) AS held,
          COALESCE(SUM(c.commission_micros) FILTER (WHERE c.status = 'in_use'), 0) AS reserved,
          COALESCE(SUM(c.commission_micros) FILTER (WHERE c.status = 'in_withdrawal'), 0) AS withdrawing
        FROM referral_commissions c JOIN users u ON u.id = c.referrer_user_id
        WHERE c.status IN ('available', 'pending', 'in_use', 'in_withdrawal')
        GROUP BY u.id, u.name, u.phone, u.public_code
        HAVING SUM(c.commission_micros) > 0
        ORDER BY SUM(c.commission_micros) DESC, u.id
    """)).mappings().all()
    keys = ("available", "held", "reserved", "withdrawing")
    people = []
    for r in rows:
        values = {k: int(r[k]) // MICROS for k in keys}
        people.append({"user_id": r["id"], "name": r["name"], "phone": r["phone"],
                       "code": r["public_code"], **values,
                       "total": sum(values.values())})
    totals = {k: sum(p[k] for p in people) for k in (*keys, "total")}
    return {"people": people, "totals": totals}


def _notify(user_id: int, title: str, body: str) -> None:
    db.session.execute(text("""
        INSERT INTO notifications (user_id, title, body, data)
        VALUES (:u, :t, :b, jsonb_build_object('type', 'balance_plan'))
    """), {"u": user_id, "t": title, "b": body})


def _close(request_id: int, approved: bool, admin_id: Optional[int]) -> None:
    db.session.execute(text("""
        UPDATE balance_plan_requests
        SET status = :s, reviewed_at = NOW(), reviewed_by = :a WHERE id = :id
    """), {"s": "approved" if approved else "rejected", "a": admin_id,
           "id": request_id})
    db.session.execute(text("""
        UPDATE referral_commissions
        SET status = :s,
            balance_request_id = CASE WHEN :keep THEN balance_request_id END
        WHERE balance_request_id = :id AND status = 'in_use'
    """), {"s": "spent" if approved else "available", "keep": approved,
           "id": request_id})


def _pending_or_error(request_id: int):
    row = db.session.execute(text("""
        SELECT * FROM balance_plan_requests WHERE id = :id FOR UPDATE
    """), {"id": request_id}).mappings().first()
    if not row or row["status"] != "pending":
        raise BalanceError("ALREADY_REVIEWED", "Esa solicitud ya fue revisada.")
    return row


def review_request(request_id: int, approve: bool, admin_id: int) -> None:
    from app.subscriptions.service import manual_grant_pro
    try:
        row = _pending_or_error(request_id)
        plan = PLANS[row["product_id"]][0]
        _close(request_id, approve, admin_id)
        if approve:
            _notify(row["user_id"], "Suscripción activada",
                    f"Activamos tu plan {plan} pagado con tu saldo.")
            # Activa 30 días y registra la comisión de quien te refirió; hace
            # commit de todo junto
            try:
                manual_grant_pro(int(row["user_id"]), row["product_id"], days=30)
            except ValueError as e:
                raise BalanceError("CANNOT_ACTIVATE", str(e))
        else:
            _notify(row["user_id"], "Solicitud de suscripción rechazada",
                    f"No se activó el plan {plan}. Tu saldo volvió a estar disponible.")
            db.session.commit()
    except Exception:
        db.session.rollback()
        raise


def cancel_for_refund(request_id: int) -> None:
    """Una comisión apartada fue reembolsada: la solicitud ya no se sostiene."""
    row = _pending_or_error(request_id)
    _close(request_id, False, None)
    _notify(row["user_id"], "Solicitud de suscripción cancelada",
            "Una compra de un referido fue reembolsada. El resto de tu saldo "
            "volvió a estar disponible.")
