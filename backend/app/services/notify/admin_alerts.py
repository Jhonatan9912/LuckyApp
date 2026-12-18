# app/services/notify/admin_alerts.py
#
# Lo que el administrador tiene que atender (campana del panel) y el aviso al
# celular cuando llega algo nuevo. La lista sale del estado real de cada
# solicitud: desaparece sola cuando se resuelve.
from __future__ import annotations

import threading
from typing import Any, Dict

from flask import current_app
from sqlalchemy import text

from app.db.database import db

MICROS = 1_000_000
MAX_ITEMS = 200

_PENDING_SQL = """
    SELECT 'withdrawal' AS kind, p.id, NULL::int AS game_id, p.user_id,
           p.amount_micros / 1000000 AS amount, NULL::text AS product_id,
           COALESCE(p.requested_at, p.created_at)::timestamptz AS at
      FROM payout_requests p
     WHERE p.status = 'requested'
    UNION ALL
    SELECT 'plan', r.id, NULL, r.user_id, r.amount_micros / 1000000,
           r.product_id, r.created_at::timestamptz
      FROM balance_plan_requests r
     WHERE r.status = 'pending'
    UNION ALL
    SELECT 'gold', t.id, t.game_id, t.user_id, t.amount, NULL,
           t.created_at::timestamptz
      FROM gold_tickets t
      JOIN gold_games g ON g.id = t.game_id
     WHERE t.status = 'pending' AND g.winning_number IS NULL
"""


def pending_summary() -> Dict[str, Any]:
    from app.services.referrals.balance_service import PLANS

    counts = {"withdrawal": 0, "plan": 0, "gold": 0}
    for kind, total in db.session.execute(text(
            f"SELECT kind, COUNT(*) FROM ({_PENDING_SQL}) x GROUP BY kind")):
        counts[kind] = int(total)
    rows = db.session.execute(text(f"""
        SELECT x.*, u.name, u.phone
          FROM ({_PENDING_SQL}) x JOIN users u ON u.id = x.user_id
         ORDER BY x.at DESC, x.id DESC
         LIMIT :n
    """), {"n": MAX_ITEMS}).mappings().all()
    items = []
    for r in rows:
        plan = PLANS.get(r["product_id"]) if r["product_id"] else None
        items.append({
            "kind": r["kind"], "id": r["id"], "game_id": r["game_id"],
            "name": r["name"], "phone": r["phone"], "amount": int(r["amount"] or 0),
            "plan": plan[0] if plan else None,
            "created_at": r["at"].isoformat() if r["at"] else None,
        })
    return {"total": sum(counts.values()), "counts": counts, "items": items}


def alert_admins(kind: str, user_id: int, title: str, detail: str) -> None:
    """Aviso al celular de los administradores. Nunca hace fallar la solicitud:
    llámese después del commit."""
    try:
        name = db.session.execute(
            text("SELECT name FROM users WHERE id = :u"), {"u": user_id}).scalar()
        tokens = db.session.execute(text("""
            SELECT d.device_token FROM device_tokens d
              JOIN users u ON u.id = d.user_id
             WHERE u.role_id = 1 AND u.deleted_at IS NULL
               AND COALESCE(d.revoked, FALSE) = FALSE
        """)).scalars().all()
        db.session.rollback()  # solo se leyó
    except Exception:
        db.session.rollback()
        current_app.logger.exception("admin alert lookup failed")
        return
    if not tokens:
        return
    app = current_app._get_current_object()
    body = f"{name or 'Un usuario'}: {detail}"

    def _send():
        from app.services.notify.push_sender import send_bulk_push
        with app.app_context():
            try:
                send_bulk_push(list(tokens), title, body,
                               data={"type": "admin_pending", "kind": kind})
            except Exception:
                app.logger.exception("admin push failed")

    threading.Thread(target=_send, daemon=True).start()
