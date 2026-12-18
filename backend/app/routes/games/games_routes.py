# backend/app/routes/games/games_routes.py
from flask import Blueprint, request, jsonify, current_app
from flask_jwt_extended import jwt_required, get_jwt_identity
from app.security.guards import admin_required
from app.db.database import db
from app.subscriptions.service import get_status as get_sub_status

# Usa el guard centralizado del service (fecha + estado)
from app.services.games.games_service import _is_user_pro

# Servicios
from app.services.games import games_service
from app.services.games.games_service import (
    generate_five_available,
    commit_selection,
    commit_selection_auto,  # 👈 NUEVO
    get_current_selection,  # ← usar la selección SOLO del juego abierto
    list_user_history,
    count_user_wins,
)



from app.services.notify.notifications_service import (
    create_notifications_for_game_winner,
)

# Resolver user_id unificado (session → bearer → X-USER-ID)
from app.security.auth_utils import resolve_user_id as _resolve_user_id

from app.services.games import modes_service

games_bp = Blueprint("games_bp", __name__, url_prefix="/api/games")


@games_bp.get("/modes")
def play_modes():
    return jsonify({"ok": True, "data": {"open": modes_service.open_modes()}}), 200


@games_bp.post("/generate")
@jwt_required(optional=True)
def generate():
    uid_raw = get_jwt_identity()  # puede ser None
    uid = int(uid_raw) if uid_raw is not None else None

    # 👇 Leer digits del query (?digits=3|4)
    try:
        digits = int(request.args.get("digits", "3"))
    except ValueError:
        digits = 3
    if digits not in (2, 3, 4, 5):
        digits = 3

    is_free_mode = (digits == 2)

    try:
        # 2 cifras es gratis: no requiere PRO
        if not is_free_mode:
            if not uid or not _is_user_pro(uid):
                return jsonify({
                    "ok": False,
                    "code": "NOT_PREMIUM",
                    "message": "Necesitas la suscripción PRO para jugar."
                }), 403

            sub_status = get_sub_status(uid)
            max_digits = sub_status.max_digits or 0

            if digits in (4, 5) and max_digits < digits:
                return jsonify({
                    "ok": False,
                    "code": "DIGITS_NOT_ALLOWED",
                    "message": f"Tu plan actual no permite jugar {digits} cifras."
                }), 403


        # 👇 PASAR digits al service
        gid, numbers = generate_five_available(uid, digits=digits)
        db.session.commit()


        return jsonify({
            "ok": True,
            "data": {
                "game_id": gid,
                "numbers": numbers
            }
        }), 200

    except games_service.ModeClosed as e:
        db.session.rollback()
        return jsonify({"ok": False, "code": "NO_NUMBERS", "message": str(e)}), 409
    except games_service.ReservationsClosed:
        db.session.rollback()
        # Las apps ya instaladas solo muestran el mensaje del código NO_NUMBERS
        return jsonify({
            "ok": False,
            "code": "NO_NUMBERS",
            "message": games_service.CLOSED_MESSAGE
        }), 409
    except games_service.NoNumbersAvailable:
        db.session.rollback()
        return jsonify({
            "ok": False,
            "code": "NO_NUMBERS",
            "message": "En este momento no hay números disponibles. Inténtalo en unos minutos."
        }), 409
    except PermissionError as e:
        db.session.rollback()
        return jsonify({"ok": False, "code": "NOT_PREMIUM", "message": str(e)}), 403
    except Exception:
        db.session.rollback()
        current_app.logger.exception("generate failed")
        return jsonify({"ok": False, "message": "Error interno del servidor"}), 500


@games_bp.post("/commit")
@jwt_required()
def commit():
    uid_raw = get_jwt_identity()
    try:
        uid = int(uid_raw)
    except (TypeError, ValueError):
        return jsonify({"error": "Token inválido"}), 401

    data = request.get_json(silent=True) or {}
    game_id = data.get("game_id")
    numbers = data.get("numbers")
    digits = data.get("digits", 3)  # 👈 nuevo campo

    if not isinstance(numbers, list):
        return jsonify({"error": "numbers debe ser una lista"}), 400

    try:
        numbers_int = [int(n) for n in numbers]
    except Exception:
        return jsonify({"error": "numbers debe contener enteros"}), 400

    try:
        digits = int(digits)
    except Exception:
        digits = 3
    if digits not in (2, 3, 4, 5):
        digits = 3


    # Clientes nuevos: leen el game_id de la respuesta y pueden pasar al juego abierto
    allow_game_switch = data.get("allow_game_switch") is True

    # 👇 SI NO VIENE game_id → crear/usar juego automáticamente
    if game_id in (None, 0, "0"):
        res = games_service.commit_selection_auto(
            uid,
            numbers_int,
            digits=digits,
        )
    else:
        if not isinstance(game_id, int):
            return jsonify({"error": "game_id inválido"}), 400
        res = commit_selection(uid, game_id, numbers_int)
        # Si el juego se llenó o cerró en el camino, los mismos números van al abierto
        if allow_game_switch and res.get("code") == "GAME_SWITCHED":
            res = games_service.commit_selection_auto(uid, numbers_int, digits=digits)

    if res.get("ok"):
        flat = {k: v for k, v in res.items() if k != "ok"}
        return jsonify({"ok": True, "data": flat}), 200

    code = res.get("code")
    if code == "NOT_PREMIUM":
        return jsonify(res), 403
    if code in ("CONFLICT", "GAME_SWITCHED"):
        return jsonify(res), 409
    return jsonify(res), 400


@games_bp.delete("/<int:game_id>/selection")
@jwt_required(optional=True)
def release(game_id: int):
    # Solo el dueño del token puede liberar su propia reserva.
    uid = _resolve_user_id()

    if uid is None:
        return jsonify({"ok": False, "code": "UNAUTHORIZED", "message": "Sin usuario"}), 401

    res = games_service.release_selection(user_id=uid, game_id=game_id)
    if not res.get("ok"):
        if res.get("code") == "GAME_LOCKED":
            return jsonify({"ok": False, "code": "GAME_LOCKED", "message": res["error"]}), 409
        current_app.logger.error("release_selection failed: %s", res.get("error"))
        return jsonify({"ok": False, "code": "RELEASE_ERROR", "message": "No se pudo liberar la reserva"}), 500

    if res.get("released", 0) == 0:
        return jsonify({"ok": False, "code": "NOT_FOUND", "message": "No había reserva previa"}), 404

    return jsonify({"ok": True, "released": res["released"]}), 200


@games_bp.get("/my-selection")
@jwt_required()
def my_selection():
    uid_raw = get_jwt_identity()
    try:
        uid = int(uid_raw)
    except (TypeError, ValueError):
        return jsonify({
            "ok": False,
            "code": "UNAUTHORIZED",
            "message": "Token inválido"
        }), 401

    try:
        digits = int(request.args.get("digits", "3"))
    except ValueError:
        digits = 3
    if digits not in (2, 3, 4, 5):
        digits = 3

    is_free_mode = (digits == 2)

    # 2 cifras es gratis: no requiere PRO
    if not is_free_mode:
        sub_status = get_sub_status(uid)

        if not sub_status.is_premium:
            return jsonify({
                "ok": False,
                "code": "NOT_PREMIUM",
                "message": "Necesitas la suscripción PRO para ver tus selecciones."
            }), 403

        if digits in (4, 5) and (sub_status.max_digits or 0) < digits:
            return jsonify({
                "ok": False,
                "code": "DIGITS_NOT_ALLOWED",
                "message": f"Tu plan actual no permite ver/jugar {digits} cifras."
            }), 403


    # 👇 Pasar digits al service
    res = get_current_selection(uid, digits=digits)

    if res.get("ok"):
        return jsonify({"ok": True, "data": res["data"]}), 200
    if res.get("code") == "NOT_FOUND":
        return jsonify({
            "ok": False,
            "code": "NOT_FOUND",
            "message": "Sin selección previa"
        }), 404
    return jsonify({
        "ok": False,
        "code": "ERROR",
        "message": res.get("message", "Error")
    }), 500

def _parse_winning_number(raw) -> int:
    """
    Acepta:
      - int: 14441
      - str: "14441"
      - str visual quinta: "1444-1"
    Devuelve int sin guion.
    """
    if raw is None:
        raise ValueError("winning_number requerido")

    s = str(raw).strip()
    # quita separadores visuales (quinta)
    s = s.replace("-", "").replace(" ", "")

    if not s.isdigit():
        raise ValueError("winning_number inválido")

    return int(s)

@games_bp.post("/<int:game_id>/announce-winner")
@admin_required
def announce_winner(game_id: int):
    body = request.get_json(silent=True) or {}
    try:
        winning_number = _parse_winning_number(body.get("winning_number"))
    except Exception as e:
        return jsonify({"ok": False, "message": str(e)}), 400


    ok, msg = games_service.set_winner(game_id=game_id, winning_number=winning_number)
    if not ok:
        return jsonify({"ok": False, "message": msg or "No se pudo cerrar el juego"}), 400

    conn = db.engine.raw_connection()
    try:
        inserted = create_notifications_for_game_winner(conn, game_id, winning_number)
    finally:
        conn.close()

    return jsonify({
        "ok": True,
        "game_id": game_id,
        "winning_number": winning_number,
        "inserted_general": inserted["general"],
        "inserted_personal": inserted["personal"],
    }), 200


@games_bp.get("/history")
@jwt_required(optional=True)
def api_history():
    uid = _resolve_user_id()
    if not uid:
        return jsonify({"error": "No autorizado"}), 403

    try:
        page = max(1, int(request.args.get("page") or 1))
        per_page = max(1, min(200, int(request.args.get("per_page") or 20)))
    except ValueError:
        page, per_page = 1, 20

    # Filtrar historial según el plan del usuario:
    # free → solo 2 cifras; PRO → hasta max_digits de su plan
    sub_status = get_sub_status(int(uid))
    max_digits = (sub_status.max_digits or 3) if sub_status.is_premium else 2

    conn = db.engine.raw_connection()
    try:
        data = list_user_history(conn, int(uid), page, per_page, max_digits=max_digits)
        return jsonify(data), 200
    finally:
        conn.close()


@games_bp.get("/my-wins")
@jwt_required(optional=True)
def api_my_wins():
    """Victorias acumuladas del usuario (para sus estrellas de ganador)."""
    uid = _resolve_user_id()
    if not uid:
        return jsonify({"error": "No autorizado"}), 403
    return jsonify({"ok": True, "wins": count_user_wins(int(uid))}), 200
