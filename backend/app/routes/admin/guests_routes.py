# Clientes sin registrar. El blueprint "admin" exige rol administrador en todo.
from functools import wraps

from flask import current_app, jsonify, request
from flask_jwt_extended import get_jwt_identity, jwt_required

from app.db.database import db
from app.services.admin import guests_service as guests
from app.services.gold.gold_service import GoldError

from . import bp


def _handled(fn):
    @wraps(fn)
    def wrapper(*args, **kwargs):
        try:
            return jsonify({"ok": True, "data": fn(*args, **kwargs)})
        except (guests.GuestError, GoldError) as e:
            db.session.rollback()
            return jsonify({"ok": False, "code": e.code, "error": str(e),
                            "message": str(e)}), e.status
        except Exception:
            db.session.rollback()
            current_app.logger.exception("guests route failed")
            return jsonify({"ok": False, "error": "Error interno del servidor"}), 500
    return wrapper


def _body() -> dict:
    data = request.get_json(silent=True)
    return data if isinstance(data, dict) else {}


@bp.get("/guests")
@jwt_required()
@_handled
def guests_list():
    return guests.list_guests()


@bp.get("/guests/numbers")
@jwt_required()
@_handled
def guests_numbers():
    return guests.suggest_numbers(request.args.get("digits", type=int))


@bp.post("/guests/reserve")
@jwt_required()
@_handled
def guests_reserve():
    d = _body()
    admin = int(get_jwt_identity())
    who = (d.get("name"), d.get("phone"), d.get("note"))
    if d.get("gold") is True:
        return guests.reserve_gold(admin, *who, d.get("numbers"),
                                   d.get("paid") is True, d.get("total"),
                                   d.get("prizes"))
    return guests.reserve_digits(admin, *who, d.get("digits"), d.get("numbers"))


@bp.patch("/guests/<int:guest_id>")
@jwt_required()
@_handled
def guests_update(guest_id):
    d = _body()
    guests.update_guest(guest_id, d.get("name"), d.get("phone"), d.get("note"))


@bp.post("/guests/<int:guest_id>/link")
@jwt_required()
@_handled
def guests_link(guest_id):
    user_id = _body().get("user_id")
    if type(user_id) is not int:
        raise guests.GuestError("INVALID", "Falta la cuenta.")
    guests.link_guest(guest_id, user_id)
