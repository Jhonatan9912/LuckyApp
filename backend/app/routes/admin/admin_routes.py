# app/routes/admin/admin_routes.py
import io
from datetime import datetime
from flask import jsonify, current_app, request, send_file
from flask_jwt_extended import jwt_required, get_jwt, get_jwt_identity
from sqlalchemy import text
from app.db.database import db
from . import bp

from app.services.admin.admin_service import get_lottery_dashboard_summary
from app.services.gold.gold_report import add_gold_games, any_detail
from app.services.admin.excel_report_service import build_excel_report
from app.services.admin.report_data import (
    COLOMBIA, DETAILS, STATES, list_report_games,
)


def _require_admin():
    """
    Valida que el usuario actual tenga role_id = 1 (admin).
    Lanza una respuesta 403 si no es admin.
    """
    try:
        claims = get_jwt() or {}
        role_id = claims.get("role_id")

        if role_id is None:
            uid = int(get_jwt_identity())
            role_id = db.session.execute(
                text("SELECT role_id FROM users WHERE id = :uid"),
                {"uid": uid},
            ).scalar()

        if int(role_id) != 1:
            return jsonify({"ok": False, "error": "Solo administradores"}), 403

        return None  # OK
    except Exception:
        current_app.logger.exception("_require_admin: role check failed")
        return jsonify({"ok": False, "error": "Rol inválido"}), 403


# -------------------------------------------------------------------
#  RESUMEN DEL DASHBOARD
# -------------------------------------------------------------------
@bp.get("/dashboard/summary")
@jwt_required()
def dashboard_summary():
    # 1) Validar admin
    resp = _require_admin()
    if resp is not None:
        return resp

    # 2) Devolver el mismo shape que usaba Flutter
    try:
        summary = get_lottery_dashboard_summary()

        # Por si el service devuelve (data, status)
        if isinstance(summary, tuple):
            summary = summary[0]

        if not isinstance(summary, dict):
            summary = {"value": summary}

        return jsonify(summary), 200
    except Exception:
        current_app.logger.exception("dashboard_summary: service error")
        return (
            jsonify(
                {"ok": False, "error": "Fallo en dashboard_summary"},
            ),
            500,
        )


# -------------------------------------------------------------------
#  EXPORTAR JUEGOS (Excel .xlsx)
#  ?game_id=N  → un solo juego
#  ?state=active|closed|all  → varios (por defecto, los activos)
#  &detail=summary|full      → con varios, resumido (por defecto) o completo
# -------------------------------------------------------------------
@bp.get("/dashboard/export-active-games")
@jwt_required()
def export_active_games():
    resp = _require_admin()
    if resp is not None:
        return resp

    state = request.args.get("state") or "active"
    if state not in STATES:
        return jsonify({"ok": False, "error": "state inválido"}), 400
    detail = request.args.get("detail") or "summary"
    if detail not in DETAILS:
        return jsonify({"ok": False, "error": "detail inválido"}), 400
    raw = request.args.get("game_id")
    try:
        game_id = int(raw) if raw else None
    except ValueError:
        return jsonify({"ok": False, "error": "game_id inválido"}), 400

    conn = None
    try:
        conn = db.engine.raw_connection()
        games = list_report_games(conn, state=state, game_id=game_id)
        if game_id is None and request.args.get("include_gold") == "1":
            games = add_gold_games(conn, games, state)
        if game_id is not None and not games:
            return jsonify({"ok": False,
                            "error": "Ese juego no tiene números reservados"}), 404
        title = (f"Reporte del juego #{game_id}" if game_id is not None else {
            "active": "Reporte de juegos activos",
            "closed": "Reporte de juegos cerrados",
            "all": "Reporte de todos los juegos",
        }[state])
        # Un solo juego siempre va completo
        full = game_id is not None or detail == "full"
        content = build_excel_report(conn, games, title, full=full, load=any_detail)
    except Exception:
        current_app.logger.exception("export_active_games failed")
        return jsonify({"ok": False, "error": "No se pudo generar el informe"}), 500
    finally:
        if conn:
            conn.close()

    stamp = datetime.now(COLOMBIA).strftime("%Y%m%d_%H%M")
    return send_file(
        io.BytesIO(content),
        mimetype="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        as_attachment=True,
        download_name=f"juegos_{game_id if game_id is not None else state}_{stamp}.xlsx",
    )
