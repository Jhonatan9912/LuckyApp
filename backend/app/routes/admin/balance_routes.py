# Solicitudes de suscripción pagadas con saldo. El blueprint exige administrador.
from flask import current_app, jsonify
from flask_jwt_extended import get_jwt_identity, jwt_required

from app.services.referrals import balance_service as balance

from . import bp


def _error(e: Exception):
    if isinstance(e, balance.BalanceError):
        return jsonify({"ok": False, "code": e.code, "error": e.message,
                        "message": e.message}), e.status
    current_app.logger.exception("balance route failed")
    return jsonify({"ok": False, "error": "Error interno del servidor"}), 500


@bp.get("/commission-balances")
@jwt_required()
def commission_balances():
    try:
        return jsonify({"ok": True, "data": balance.client_balances()})
    except Exception as e:
        return _error(e)


@bp.get("/balance-requests")
@jwt_required()
def balance_requests():
    try:
        return jsonify({"ok": True, "data": balance.list_requests()})
    except Exception as e:
        return _error(e)


@bp.post("/balance-requests/<int:request_id>/<any(approve, reject):action>")
@jwt_required()
def balance_review(request_id, action):
    try:
        balance.review_request(request_id, action == "approve",
                               int(get_jwt_identity()))
        return jsonify({"ok": True, "data": None})
    except Exception as e:
        return _error(e)
