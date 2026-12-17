# app/security/input_guard.py
#
# Rechaza con 400 las peticiones mal formadas antes de que lleguen a las rutas
# o a la base de datos (antes respondían "error interno").
from __future__ import annotations

import re

from flask import request
from sqlalchemy.exc import DataError

# Parámetros de la URL que deben ser números enteros de tamaño razonable
_QUERY_INTS = ("user_id", "userId", "game_id", "gameId", "lottery_id",
               "page", "per_page", "limit", "offset", "days", "minutes", "digits")
# Campos del cuerpo que deben ser números
_BODY_IDS = ("user_id", "userId", "game_id", "gameId", "lottery_id", "role_id")
# Campos del cuerpo que deben ser texto
_BODY_TEXTS = ("name", "email", "note", "code", "password", "new_password",
               "newPassword", "reset_token", "resetToken", "device_token",
               "platform", "purchaseToken", "subscriptionId", "product_id",
               "productId", "package_name", "packageName", "purchase_id",
               "purchaseId", "verification_data", "verificationData",
               "observations", "reason", "status", "lottery_name", "played_date", "played_time")
_INT = re.compile(r"-?\d{1,12}")
_MAX_INT = 2 ** 63 - 1


def _unsafe_value(value, depth=0) -> bool:
    """Caracteres nulos, números gigantes o estructuras exageradas."""
    if depth > 8:
        return True
    if isinstance(value, str):
        return "\x00" in value
    if isinstance(value, (int, float)):
        return abs(value) > _MAX_INT
    if isinstance(value, list):
        return any(_unsafe_value(v, depth + 1) for v in value)
    if isinstance(value, dict):
        return any(_unsafe_value(k, depth + 1) or _unsafe_value(v, depth + 1)
                   for k, v in value.items())
    return False


def _bad_query() -> bool:
    status = request.args.get("status", "")
    if status and not re.fullmatch(r"[A-Za-z_]{1,30}", status):
        return True
    for key, value in request.args.items(multi=True):
        if "\x00" in key or "\x00" in value:
            return True
        if key in _QUERY_INTS and value.strip() and not _INT.fullmatch(value.strip()):
            return True
        if key in ("limit", "offset") and value.strip().startswith("-"):
            return True
    return False


def _bad_body() -> bool:
    if not request.is_json:
        return False
    body = request.get_json(silent=True)
    if body is None:
        return False  # vacío o ilegible: cada ruta ya lo maneja
    if not isinstance(body, dict) or _unsafe_value(body):
        return True
    # Los avisos de Google y RevenueCat traen su propio formato
    if request.path.endswith("/rtdn"):
        return not isinstance(body.get("message", {}), dict)
    if request.path.startswith("/webhooks/"):
        return False
    for key in _BODY_TEXTS:
        if body.get(key) is not None and not isinstance(body[key], str):
            return True
    for key in _BODY_IDS:
        value = body.get(key)
        if value is None or value == "":
            continue
        if isinstance(value, bool) or not isinstance(value, (int, str)):
            return True
        if isinstance(value, str) and not _INT.fullmatch(value.strip()):
            return True
    for key in ("ids", "request_ids"):
        value = body.get(key)
        if value is not None and (not isinstance(value, list)
                                  or any(isinstance(v, (list, dict)) for v in value)):
            return True
    return False


def install_input_guard(app) -> None:
    invalid = {"ok": False, "code": "BAD_REQUEST", "error": "Datos inválidos",
               "message": "Datos inválidos"}

    @app.before_request
    def _reject_malformed():
        if _bad_query() or _bad_body():
            return invalid, 400
        return None

    @app.errorhandler(DataError)
    def _bad_data(_e):
        app.logger.warning("dato inválido en %s", request.path)
        return invalid, 400
