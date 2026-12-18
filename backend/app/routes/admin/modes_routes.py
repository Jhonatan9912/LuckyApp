# Qué modalidades se pueden jugar. El blueprint exige administrador.
from flask import jsonify, request
from flask_jwt_extended import jwt_required

from app.services.games import modes_service as modes

from . import bp


@bp.put("/play-modes")
@jwt_required()
def set_play_modes():
    data = request.get_json(silent=True) or {}
    try:
        return jsonify({"ok": True, "data": {"open": modes.set_open_modes(data.get("open"))}})
    except ValueError as e:
        return jsonify({"ok": False, "error": str(e), "message": str(e)}), 400
