# Campana del administrador. El blueprint exige rol administrador.
from flask import current_app, jsonify
from flask_jwt_extended import jwt_required

from app.services.notify import admin_alerts

from . import bp


@bp.get("/pending")
@jwt_required()
def admin_pending():
    try:
        return jsonify({"ok": True, "data": admin_alerts.pending_summary()})
    except Exception:
        current_app.logger.exception("admin pending failed")
        return jsonify({"ok": False, "error": "Error interno del servidor"}), 500
