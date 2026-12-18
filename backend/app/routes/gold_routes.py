# app/routes/gold_routes.py
"""Rutas del juego Gold: jugador (/api/gold) y administrador (/api/admin/gold)."""
import io
import logging
from datetime import datetime
from functools import wraps

from flask import Blueprint, Response, jsonify, request, send_file
from flask_jwt_extended import get_jwt_identity, jwt_required

from app.services.notify.admin_alerts import alert_admins
from app.db.database import db
from app.security.guards import current_user_id, protect_blueprint_admin
from app.services.admin.excel_report_service import build_excel_report
from app.services.admin.report_data import COLOMBIA, DETAILS, STATES
from app.services.admin.report_service import build_games_report
from app.services.gold import gold_service as gold
from app.services.gold.gold_report import gold_detail, list_gold_report_games

gold_bp = Blueprint("gold_bp", __name__, url_prefix="/api/gold")
admin_gold_bp = Blueprint("admin_gold_bp", __name__, url_prefix="/api/admin/gold")
# Todas las rutas de administración exigen rol administrador
protect_blueprint_admin(admin_gold_bp)

log = logging.getLogger("gold")
_XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _handled(fn):
    """Respuestas iguales para errores del juego y fallos inesperados."""
    @wraps(fn)
    def wrapper(*args, **kwargs):
        try:
            return fn(*args, **kwargs)
        except gold.GoldError as e:
            db.session.rollback()
            return jsonify({"ok": False, "code": e.code, "message": e.message,
                            "error": e.message}), e.status
        except Exception:
            db.session.rollback()
            log.exception("gold %s failed", request.endpoint)
            return jsonify({"ok": False, "code": "ERROR",
                            "message": "Error interno del servidor",
                            "error": "Error interno del servidor"}), 500
    return wrapper


def _body() -> dict:
    data = request.get_json(silent=True)
    return data if isinstance(data, dict) else {}


# ───────────────────────── Jugador ─────────────────────────

@gold_bp.get("/state")
@jwt_required()
@_handled
def state():
    return jsonify({"ok": True, "data": gold.player_state(int(get_jwt_identity()))})


@gold_bp.post("/reserve")
@jwt_required()
@_handled
def reserve():
    data = _body()
    result = gold.reserve(int(get_jwt_identity()), data.get("numbers"),
                          data.get("total"), data.get("prize"), data.get("prizes"),
                          use_balance=data.get("use_balance") is True)
    ticket = result["ticket"]
    if ticket["status"] == "pending":
        alert_admins("gold", int(get_jwt_identity()), "Reserva Gold por aprobar",
                     f"reservó en el Gold #{ticket['game_id']}")
    return jsonify({"ok": True, "data": result})


# ───────────────────────── Administrador ─────────────────────────

@admin_gold_bp.get("/settings")
@_handled
def settings():
    return jsonify({"ok": True, "data": gold.get_settings()})


@admin_gold_bp.put("/settings")
@_handled
def update_settings():
    return jsonify({"ok": True, "data": gold.save_settings(_body(), current_user_id())})


@admin_gold_bp.get("/games")
@_handled
def games():
    return jsonify({"ok": True, "items": gold.admin_games()})


@admin_gold_bp.get("/participations")
@_handled
def participations():
    state_filter = request.args.get("state") or "active"
    if state_filter not in ("active", "historical"):
        raise gold.GoldError("INVALID", "Filtro inválido.")
    return jsonify({"ok": True, "items": gold.admin_participations(state_filter)})


@admin_gold_bp.get("/games/<int:game_id>/tickets")
@_handled
def tickets(game_id: int):
    return jsonify({"ok": True, "items": gold.admin_tickets(game_id)})


@admin_gold_bp.post("/tickets/<int:ticket_id>/<any(approve, reject):action>")
@_handled
def review(ticket_id: int, action: str):
    ticket = gold.review_ticket(ticket_id, action == "approve", current_user_id())
    return jsonify({"ok": True, "data": ticket})


@admin_gold_bp.put("/games/<int:game_id>/schedule")
@_handled
def schedule(game_id: int):
    gold.schedule_game(game_id, _body())
    return jsonify({"ok": True})


@admin_gold_bp.post("/games/<int:game_id>/winner")
@_handled
def winner(game_id: int):
    body = _body()
    numbers = body.get("winning_numbers")
    # Las versiones anteriores envían uno solo: sirve si el juego tiene un premio
    if numbers is None and body.get("winning_number") is not None:
        numbers = [body["winning_number"]]
    result = gold.set_winner(game_id, numbers)
    return jsonify({"ok": True, "data": result})


@admin_gold_bp.get("/report/<any(pdf, excel):kind>")
@_handled
def report(kind: str):
    """?game_id=N (completo) o ?state=active|closed|all&detail=summary|full"""
    state_filter = request.args.get("state") or "all"
    detail = request.args.get("detail") or "summary"
    if state_filter not in STATES or detail not in DETAILS:
        raise gold.GoldError("INVALID", "Filtro inválido.")
    raw = request.args.get("game_id")
    try:
        game_id = int(raw) if raw else None
    except ValueError:
        raise gold.GoldError("INVALID", "game_id inválido")

    conn = db.engine.raw_connection()
    try:
        found = list_gold_report_games(conn, state=state_filter, game_id=game_id)
        if not found:
            raise gold.GoldError("NOT_FOUND", "No hay juegos Gold con reservas.", 404)
        full = game_id is not None or detail == "full"
        stamp = datetime.now(COLOMBIA).strftime("%Y%m%d_%H%M")
        name = f"gold_{game_id if game_id is not None else state_filter}_{stamp}"
        if kind == "pdf":
            content = build_games_report(conn, found, full=full, load=gold_detail)
            return Response(content, mimetype="application/pdf", headers={
                "Content-Disposition": f'attachment; filename="{name}.pdf"'})
        title = (f"Reporte Gold #{game_id}" if game_id is not None
                 else "Reporte de juegos Gold")
        content = build_excel_report(conn, found, title, full=full, load=gold_detail)
        return send_file(io.BytesIO(content), mimetype=_XLSX, as_attachment=True,
                         download_name=f"{name}.xlsx")
    finally:
        conn.close()
