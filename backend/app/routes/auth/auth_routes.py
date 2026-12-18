# backend/app/routes/auth/auth_routes.py
from flask import Blueprint, request, jsonify, current_app
from datetime import timedelta
import time
from flask_jwt_extended import (
    create_access_token,
    create_refresh_token,   # <-- NUEVO
    jwt_required,
    get_jwt_identity,
    get_jwt,                # <-- NUEVO
)
from app.services.auth.auth_service import login_with_phone, AuthError, get_profile
from app.models.user import User
from app.models.token_blocklist import TokenBlocklist
from app.db.database import db
from app.security.guards import (
    client_ip, rate_limited, reset_rate_limit, too_many_requests, get_role_id,
)
import os
import re

# Límites de intentos de login (ajustables por variables de entorno).
# El límite corto es por celular y conexión: quien se equivoque a propósito con
# el celular de otro solo se bloquea a sí mismo. El total por celular es más
# amplio y frena ataques repartidos entre muchas conexiones.
_LOGIN_PER_ACCOUNT = int(os.getenv("LOGIN_MAX_PER_ACCOUNT", "8"))      # celular+IP / 15 min
_LOGIN_PER_ACCOUNT_TOTAL = int(os.getenv("LOGIN_MAX_PER_ACCOUNT_TOTAL", "40"))
_LOGIN_PER_IP = int(os.getenv("LOGIN_MAX_PER_IP", "60"))               # por IP / 15 min
_LOGIN_WINDOW = 15 * 60

# La sesión se cierra tras 90 días sin usar la app; usándola, se renueva sola
_REFRESH_DAYS = 90
_RENEW_AFTER_DAYS = 30
_DAY = 86400


def _new_refresh(identity: str, rid: int) -> str:
    return create_refresh_token(
        identity=identity,
        additional_claims={"rid": rid},
        expires_delta=timedelta(days=_REFRESH_DAYS),
    )

auth_bp = Blueprint("auth_bp", __name__, url_prefix="/api/auth")

def _to_int(value, default=0):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default

@auth_bp.post("/login")
def login():
    data = request.get_json(silent=True) or {}
    phone = str(data.get("phone") or "").strip()
    password = str(data.get("password") or "")

    if not phone or not password:
        return jsonify({"ok": False, "error": "phone y password son requeridos"}), 400
    if len(phone) > 32 or len(password) > 256:
        return jsonify({"ok": False, "error": "Número de celular o contraseña inválidos"}), 401

    # Frena ataques de fuerza bruta: por cuenta (últimos 10 dígitos) y por IP.
    phone_key = re.sub(r"\D", "", phone)[-10:]
    account_key = f"login:acct:{phone_key}"
    pair_key = f"login:pair:{phone_key}:{client_ip()}"
    # En este orden: una conexión ya bloqueada no sigue sumando al total
    if (rate_limited(f"login:ip:{client_ip()}", _LOGIN_PER_IP, _LOGIN_WINDOW)
            or rate_limited(pair_key, _LOGIN_PER_ACCOUNT, _LOGIN_WINDOW)
            or rate_limited(account_key, _LOGIN_PER_ACCOUNT_TOTAL, _LOGIN_WINDOW)):
        return too_many_requests()

    try:
        user = login_with_phone(phone, password)   # user incluye role_id
        reset_rate_limit(pair_key)
        reset_rate_limit(account_key)

        # === USA el role_id REAL; si viene None, default 2 (estándar) ===
        raw_rid = user.get("role_id", None)
        rid = 2 if raw_rid is None else int(raw_rid)

        # Access corto (renovable con refresh)
        access_token = create_access_token(
            identity=str(user["id"]),
            additional_claims={"rid": rid},
            expires_delta=timedelta(hours=12),
        )

        refresh_token = _new_refresh(str(user["id"]), rid)

        return jsonify({
            "ok": True,
            "access_token": access_token,
            "refresh_token": refresh_token,     # <-- NUEVO
            "token_type": "Bearer",
            "user": {
                "id": int(user["id"]),
                "name": user.get("name"),
                "role_id": rid,
                "public_code": getattr(User.query.get(user["id"]), "public_code", None),  # opcional
            }
        }), 200

    except AuthError as e:
        return jsonify({"ok": False, "error": str(e)}), 401
    except Exception:
        current_app.logger.exception("Error inesperado en /api/auth/login")
        return jsonify({"ok": False, "error": "Error interno"}), 500

@auth_bp.post("/refresh")
@jwt_required(refresh=True)
def refresh():
    """
    Intercambia un refresh token válido por un nuevo access token.
    """
    uid_str = get_jwt_identity()
    claims = get_jwt() or {}
    age = time.time() - int(claims.get("iat", 0))
    # Las sesiones antiguas se emitieron por 10 años: valen como las nuevas
    if age > _REFRESH_DAYS * _DAY:
        return jsonify({"ok": False,
                        "error": "Tu sesión venció. Inicia sesión de nuevo."}), 401
    # El rol se lee de la BD: si a un admin le quitan el rol, su próximo
    # token ya no lo tendrá. Si el usuario fue eliminado, no se renueva.
    rid = get_role_id(_to_int(uid_str, 0))
    if rid is None:
        return jsonify({"ok": False, "error": "Usuario no encontrado"}), 401

    new_access = create_access_token(
        identity=str(uid_str),
        additional_claims={"rid": rid},
        expires_delta=timedelta(hours=12),
    )
    body = {"ok": True, "access_token": new_access, "token_type": "Bearer"}
    long_lived = (int(claims.get("exp", 0)) - int(claims.get("iat", 0))
                  > (_REFRESH_DAYS + 1) * _DAY)
    if long_lived or age > _RENEW_AFTER_DAYS * _DAY:
        body["refresh_token"] = _new_refresh(str(uid_str), rid)
    return jsonify(body), 200

@auth_bp.post("/logout")
@jwt_required()
def logout_access():
    j = get_jwt() or {}
    jti = j.get("jti")
    uid = get_jwt_identity()

    db.session.add(TokenBlocklist(jti=jti, token_type="access", user_id=int(uid)))
    db.session.commit()

    return jsonify({"ok": True, "revoked": True, "type": "access"}), 200

@auth_bp.post("/logout/refresh")
@jwt_required(refresh=True)
def logout_refresh():
    j = get_jwt() or {}
    jti = j.get("jti")
    uid = get_jwt_identity()

    db.session.add(TokenBlocklist(jti=jti, token_type="refresh", user_id=int(uid)))
    db.session.commit()

    return jsonify({"ok": True, "revoked": True, "type": "refresh"}), 200

@auth_bp.get("/me")
@jwt_required()
def me():
    uid_str = get_jwt_identity()
    try:
        user_id = int(uid_str)
    except (TypeError, ValueError):
        return jsonify({"ok": False, "error": "Token inválido"}), 401

    profile = get_profile(user_id)
    if not profile:
        return jsonify({"ok": False, "error": "Usuario no encontrado"}), 404

    return jsonify({"ok": True, **profile}), 200
