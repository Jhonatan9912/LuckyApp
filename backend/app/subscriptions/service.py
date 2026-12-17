# app/subscriptions/service.py
from dataclasses import dataclass
from typing import Optional, Dict, Any

from app.db.database import db
from app.security.guards import is_admin
from app.subscriptions.models import UserSubscription
from app.subscriptions.google_play_client import build_android_publisher
import os
from googleapiclient.errors import HttpError
from sqlalchemy import or_
from datetime import datetime, timezone, timedelta
from app.services.referrals.referral_service import register_referral_commission
import json
from flask import current_app
from sqlalchemy import text
from app.observability.metrics import (
    SUBS_SYNC_OK, SUBS_SYNC_ERR,
    RTDN_RCVD, RTDN_ERR,
    RECONCILE_UPD, RECONCILE_ERR
)

_STATUS_CACHE = {}
_STATUS_CACHE_LOADED_AT = None
_STATUS_CACHE_TTL_MIN = 10

def _load_status_catalog(force: bool = False):
    """Carga subscription_status_catalog en caché (clave -> dict con label_es y grant_access)."""
    from datetime import timedelta
    global _STATUS_CACHE, _STATUS_CACHE_LOADED_AT

    now = _now_utc()
    if not force and _STATUS_CACHE_LOADED_AT and (now - _STATUS_CACHE_LOADED_AT) < timedelta(minutes=_STATUS_CACHE_TTL_MIN):
        return

    rows = db.session.execute(text("""
        SELECT status_key, label_es, grant_access
        FROM subscription_status_catalog
    """)).fetchall()

    cache = {}
    for status_key, label_es, grant_access in rows:
        key = (status_key or "").strip().lower()
        if key:
            cache[key] = {"label_es": label_es, "grant_access": bool(grant_access)}

    _STATUS_CACHE = cache
    _STATUS_CACHE_LOADED_AT = now

def _catalog_get(key: str) -> dict:
    _load_status_catalog()
    return _STATUS_CACHE.get((key or "").strip().lower(), {"label_es": key or "none", "grant_access": False})

def _map_gp_state_to_key(subscription_state: str, auto_renewing: Optional[bool]) -> str:
    """Normaliza estado de Google → clave interna del catálogo."""
    s = (subscription_state or "").upper().removeprefix("SUBSCRIPTION_STATE_")
    # Sin cobro confirmado no hay plan
    if s == "PENDING":
        return "on_hold"
    if s in ("EXPIRED", "PENDING_PURCHASE_CANCELED", "UNSPECIFIED"):
        return "expired"
    if s in ("IN_GRACE_PERIOD", "GRACE"):
        return "grace"
    if s in ("ON_HOLD",):
        return "on_hold"
    if s in ("PAUSED",):
        return "on_hold"  # la base no admite "paused"
    if auto_renewing is False:
        return "canceled"
    return "active"

# --- Helpers de compatibilidad con nombres de columnas viejas/nuevas ----
def _set_attr(sub, candidates: list[str], value):
    """Escribe en el primer atributo existente de la lista."""
    for name in candidates:
        if hasattr(sub, name):
            setattr(sub, name, value)
            return name
    # si no existe ninguno, crea el primero como fallback
    setattr(sub, candidates[0], value)
    return candidates[0]

def _get_attr(sub, candidates: list[str], default=None):
    for name in candidates:
        if hasattr(sub, name):
            return getattr(sub, name)
    return default

def _log_event(event: str, **fields):
    try:
        current_app.logger.info(json.dumps({"event": event, **fields}, default=str))
    except Exception:
        # Fallback por si no hay app context
        print(json.dumps({"event": event, **fields}, default=str))

def _credit_referral_if_any(*, purchaser_user_id: int, product_id: str,
                            purchase_token: str, order_id: str | None,
                            price_amount_micros: int, price_currency_code: str,
                            event_time=None):
    """Crea UNA comisión por compra/renovación (idempotente por token+order_id)."""
    try:
        # 🚧 Normaliza event_time a datetime aware UTC
        if event_time is not None:
            if isinstance(event_time, datetime):
                if event_time.tzinfo is None:
                    event_time = event_time.replace(tzinfo=timezone.utc)
                else:
                    event_time = event_time.astimezone(timezone.utc)
            else:
                # _parse_gp_time ya convierte ms/seg/RFC3339 → datetime UTC
                event_time = _parse_gp_time(event_time)

        register_referral_commission(
            referred_user_id=purchaser_user_id,
            product_id=product_id or "unknown",
            amount_micros=price_amount_micros or 0,
            currency_code=price_currency_code or "COP",
            purchase_token=purchase_token,
            order_id=order_id,
            source="google_play",
            event_time=event_time,  # ✅ siempre datetime UTC o None
        )
    except Exception:
        db.session.rollback()
        raise

# Estados en los que el periodo vigente ya está cobrado. "CANCELED" es quien apagó
# la renovación pero pagó este periodo. En gracia, en espera, pausada o pendiente
# el cobro no se ha hecho.
_PAID_STATES = ("SUBSCRIPTION_STATE_ACTIVE", "SUBSCRIPTION_STATE_CANCELED")


def _credit_google_purchase(*, user_id: int, gp: dict, line: dict, product_id: str,
                            purchase_token: str, expiry_dt: Optional[datetime]) -> None:
    """
    Comisión de una compra o renovación de Google Play: una por cada orden
    cobrada, sobre el precio del plan. No hay comisión en pruebas (gratuitas o de
    probadores) ni sin cobro. Los 3 días de retención empiezan al registrarla.
    """
    # Google informa el número de la última orden cobrada de cada renovación
    order_id = line.get("latestSuccessfulOrderId") or gp.get("latestOrderId")
    price_micros, currency = _price_from_catalog(product_id, default_currency="COP")
    reason = None
    if (gp.get("subscriptionState") or "").upper() not in _PAID_STATES:
        reason = "not_paid_state"
    elif not expiry_dt or expiry_dt <= _now_utc():
        reason = "expired"
    elif "testPurchase" in gp:
        reason = "test_purchase"
    elif "freeTrial" in (line.get("offerPhase") or {}):
        reason = "free_trial"
    elif not order_id:
        reason = "no_order_id"
    elif price_micros <= 0:
        reason = "no_price_for_product"
    if reason:
        _log_event("referral_commission_skipped", user_id=user_id,
                   product_id=product_id, reason=reason)
        return

    _credit_referral_if_any(
        purchaser_user_id=int(user_id),
        product_id=product_id,
        purchase_token=purchase_token,
        order_id=order_id,
        price_amount_micros=price_micros,
        price_currency_code=currency,
        event_time=_now_utc(),
    )


@dataclass
class SubscriptionStatus:
    user_id: Optional[int]
    entitlement: str
    is_premium: bool
    expires_at: Optional[str]
    status: str
    reason: Optional[str] = None              # inicio del periodo vigente
    since: Optional[str] = None
    auto_renewing: Optional[bool] = None
    plan: str = "none"
    max_digits: Optional[int] = None
    is_trial: bool = False  # True cuando el acceso es prueba gratuita (cm_prueba_*)

    def to_json(self) -> Dict[str, Any]:
        return {
            "userId": self.user_id,
            "entitlement": self.entitlement,
            "isPremium": self.is_premium,
            "expiresAt": self.expires_at,
            "status": self.status,
            "reason": self.reason,
            "since": self.since,
            "autoRenewing": self.auto_renewing,
            "statusLabel": _catalog_get(self.status)["label_es"],
            "plan": self.plan,
            "maxDigits": self.max_digits,
            "isTrial": self.is_trial,
        }


def _now_utc() -> datetime:
    return datetime.now(timezone.utc)


def _to_aware_utc(dt: Optional[datetime]) -> Optional[datetime]:
    """Normaliza cualquier datetime a 'aware UTC'. Si es None, devuelve None."""
    if dt is None:
        return None
    if dt.tzinfo is None:
        # Asume que el valor guardado es UTC naive y lo marca como UTC.
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)

def _decide_status(subscription_state: str, auto_renewing: Optional[bool], expiry_dt: Optional[datetime]) -> tuple[str, bool]:
    """
    Devuelve (status_key, is_premium) usando el catálogo:
    - is_premium = catalog.grant_access AND no vencida.
    """
    now = _now_utc()
    if not expiry_dt or expiry_dt <= now:
        return "expired", False

    key = _map_gp_state_to_key(subscription_state, auto_renewing)
    grant = _catalog_get(key)["grant_access"]
    return key, bool(grant)


def _parse_gp_time(v) -> Optional[datetime]:
    """
    Acepta:
      - int/float o str numérica en milisegundos/segundos desde epoch
      - str en RFC3339/ISO8601 (p. ej. '2025-09-01T16:38:06.465Z')
    Devuelve datetime timezone-aware en UTC o None.
    """
    if v is None:
        return None
    try:
        if isinstance(v, (int, float)):
            iv = int(v)
            # Heurística: > 1e12 => milisegundos
            return datetime.fromtimestamp(iv / 1000.0 if iv > 1_000_000_000_000 else iv, tz=timezone.utc)
        if isinstance(v, str):
            s = v.strip()
            if s.isdigit():
                iv = int(s)
                return datetime.fromtimestamp(iv / 1000.0 if iv > 1_000_000_000_000 else iv, tz=timezone.utc)
            # RFC3339 -> ISO compatible
            s = s.replace('Z', '+00:00')
            return datetime.fromisoformat(s).astimezone(timezone.utc)
    except Exception:
        return None

def _pick_line_item(line_items: list[dict]) -> dict:
    """
    Devuelve el lineItem más relevante:

    1) Si hay uno cuyo periodo [start, expiry) contiene 'now', devuelve ese.
    2) Si no, el de expiración futura más cercana.
    3) Si solo hay pasados, el de expiración más reciente.
    """
    items = [li for li in (line_items or []) if isinstance(li, dict)]
    if not items:
        return {}

    now = _now_utc()

    def _period(li: dict):
        start_raw = li.get("startTime") or li.get("startTimeMillis")
        exp_raw = li.get("expiryTime") or li.get("expiryTimeMillis")
        start = _parse_gp_time(start_raw)
        end = _parse_gp_time(exp_raw)
        return start, end

    current_li = None
    current_end = None

    upcoming_li = None
    upcoming_end = None

    past_li = None
    past_end = None

    for li in items:
        start, end = _period(li)
        if end is None:
            continue

        # 1) Periodo vigente: start <= now < end
        if start and start <= now < end:
            if current_li is None or end < current_end:
                current_li, current_end = li, end
            continue

        # 2) Futuros (todavía no empiezan): end > now
        if end > now:
            if upcoming_li is None or end < upcoming_end:
                upcoming_li, upcoming_end = li, end
            continue

        # 3) Pasados: end <= now
        if past_li is None or end > past_end:
            past_li, past_end = li, end

    if current_li is not None:
        return current_li
    if upcoming_li is not None:
        return upcoming_li
    if past_li is not None:
        return past_li

    # Fallback extremo
    return items[0]

def _price_from_catalog(product_id: str, default_currency: str = "COP") -> tuple[int, str]:
    """
    Precios por defecto para cuando NO tenemos info real de Google.
    (COP en micros: 1 COP = 1_000_000 micros)
    """
    CATALOG = {
        # Pruebas gratuitas por cifras (precio 0, sin comisión)
        "cm_prueba_2":     (0, "COP"),
        "cm_prueba_3":     (0, "COP"),
        "cm_prueba_4":     (0, "COP"),
        "cm_prueba_5":     (0, "COP"),
        "cm_prueba":       (0, "COP"),  # legacy
        # Planes de pago
        "cms_suscripcion": (10_000_000_000,  "COP"),
        "cml_suscripcion": (20_000_000_000,  "COP"),
        "cm_suscripcion":  (60_000_000_000,  "COP"),
        "cmu_suscripcion": (100_000_000_000, "COP"),
    }

    pid = (product_id or "").strip()

    # match exacto
    if pid in CATALOG:
        return CATALOG[pid]

    # match por prefijo (por si llega algo como "cmu_suscripcion:ultra-mensual")
    for k, v in CATALOG.items():
        if pid.startswith(k):
            return v

    return (0, default_currency)


def _is_trial_product(product_id: str) -> bool:
    return (product_id or "").strip().startswith("cm_prueba")

def _infer_plan_from_product_id(product_id: str) -> tuple[str, Optional[int]]:
    """Devuelve (plan, max_digits) según el product_id."""
    pid = (product_id or "").strip()

    # Pruebas gratuitas por cifra específica
    if pid.startswith("cm_prueba_5"): return "ultra",   5
    if pid.startswith("cm_prueba_4"): return "full",    4
    if pid.startswith("cm_prueba_3"): return "basic",   3
    if pid.startswith("cm_prueba_2"): return "starter", 2
    if pid.startswith("cm_prueba"):   return "ultra",   5  # legacy

    # Planes de pago
    if pid.startswith("cmu_suscripcion"): return "ultra",   5
    if pid.startswith("cm_suscripcion"):  return "full",    4
    if pid.startswith("cml_suscripcion"): return "basic",   3
    if pid.startswith("cms_suscripcion"): return "starter", 2

    return "none", None

def expire_all_stale() -> int:
    """
    Marca como expired TODAS las suscripciones cuya expires_at < NOW() pero
    que aún tienen is_premium=true o status <> 'expired'.
    Seguro llamar en cualquier momento; es idempotente.
    Devuelve el número de filas actualizadas.
    """
    result = db.session.execute(text("""
        UPDATE user_subscriptions
           SET status     = 'expired',
               is_premium = false
         WHERE expires_at IS NOT NULL
           AND expires_at < NOW()
           AND (status <> 'expired' OR is_premium = true)
    """))
    db.session.commit()
    updated = result.rowcount
    _log_event("expire_stale_batch", updated=updated)
    return updated


def get_status(user_id: Optional[int], admin_access: bool = True) -> SubscriptionStatus:
    """
    Estado de la suscripción. El administrador juega todos los modos sin pagar;
    con admin_access=False se devuelve solo lo que realmente tiene contratado.
    """
    if admin_access and user_id and is_admin(int(user_id)):
        return SubscriptionStatus(
            user_id=int(user_id),
            entitlement="pro",
            is_premium=True,
            expires_at=_NO_EXPIRY.isoformat(),
            status="active",
            reason="admin",
            plan="ultra",
            max_digits=5,
        )
    if not user_id:
        return SubscriptionStatus(
            user_id=None,
            entitlement="pro",
            is_premium=False,
            expires_at=None,
            status="none",
            reason="not_authenticated",
            plan="none",
            max_digits=None,
        )


    uid = int(user_id)

    # 🔁 Housekeeping: expira suscripciones PRO viejas de este usuario
    db.session.execute(text("""
        UPDATE user_subscriptions
           SET status = 'expired',
               is_premium = false
         WHERE user_id = :uid
           AND entitlement = 'pro'
           AND expires_at IS NOT NULL
           AND expires_at < NOW()
           AND (status <> 'expired' OR is_premium = true)
    """), {"uid": uid})
    db.session.commit()

    # Buscar la suscripción PRO más reciente del usuario
    q = (
        UserSubscription.query
        .filter_by(user_id=uid, entitlement="pro")
        .order_by(UserSubscription.expires_at.desc().nullslast())
    )

    sub: Optional[UserSubscription] = q.first()
    if not sub:
        return SubscriptionStatus(
            user_id=uid,
            entitlement="pro",
            is_premium=False,
            expires_at=None,
            status="none",
            plan="none",
            max_digits=None,
        )


    end_at_utc: Optional[datetime] = _to_aware_utc(
        _get_attr(sub, ["expires_at", "current_period_end"])
    )
    start_at_utc: Optional[datetime] = _to_aware_utc(
        _get_attr(sub, ["period_start", "current_period_start"])
    )
    status_str: str = getattr(sub, "status", "none") or "none"
    auto_renewing: bool = bool(getattr(sub, "auto_renewing", False))

    now = _now_utc()
    not_expired = bool(end_at_utc and end_at_utc > now)

    # Si ya está vencida, forzamos status lógico a 'expired'
    if not not_expired:
        status_str = "expired"

    grant = _catalog_get(status_str)["grant_access"]
    is_premium = bool(not_expired and grant)

    product_id = _get_attr(sub, ["product_id", "last_product_id"], "") or ""
    plan, max_digits = _infer_plan_from_product_id(product_id)
    is_trial = _is_trial_product(product_id)

    if not is_premium:
        plan = "none"
        max_digits = None
        is_trial = False

    return SubscriptionStatus(
        user_id=uid,
        entitlement="pro",
        is_premium=is_premium,
        expires_at=end_at_utc.isoformat() if end_at_utc else None,
        status=status_str,
        since=start_at_utc.isoformat() if start_at_utc else None,
        auto_renewing=auto_renewing,
        plan=plan,
        max_digits=max_digits,
        is_trial=is_trial,
    )


def cancel(user_id: int) -> Dict[str, Any]:
    """
    Cancela la suscripción del usuario (idempotente).
    - NO apaga is_active inmediatamente; el usuario conserva PRO hasta current_period_end.
    """
    sub: Optional[UserSubscription] = (
        UserSubscription.query
        .filter_by(user_id=int(user_id), entitlement="pro")
        .first()
    )

    if not sub:
        return {"ok": True, "already": True}

    # Si ya está cancelada, no hacemos nada.
    if getattr(sub, "status", None) == "canceled":
        return {"ok": True, "already": True}

    # Marca cancelado pero respeta el periodo vigente
    sub.status = "canceled"
    # Refleja que no se renovará automáticamente (si existe la columna)
    if hasattr(sub, "auto_renewing"):
        sub.auto_renewing = False

    db.session.add(sub)
    db.session.commit()
    return {"ok": True}

def manual_grant_pro(
    user_id: int,
    product_id: str,
    days: int = 30,
) -> Dict[str, Any]:
    """
    Activa o renueva la suscripción PRO de forma manual (ej. pago por WhatsApp).

    - NO llama a Google Play.
    - NO usa purchase_token real (usamos uno sintético para trazabilidad).
    - Extiende días sobre la fecha de expiración actual si aún estaba activa.
    - Si el usuario tiene referidor, crea una comisión de referidos (source=manual_offline).
    """
    # Varios toques a la vez no deben activar (ni pagar comisión) dos veces: el
    # segundo espera aquí hasta que el primero termine
    db.session.execute(text("SELECT pg_advisory_xact_lock(7304, :uid)"),
                       {"uid": int(user_id)})

    # ⛔ Blindaje: si ya tiene PRO activa, no permitir renovarla manualmente
    cur = db.session.execute(text("""
        SELECT is_premium, expires_at
        FROM user_subscriptions
        WHERE user_id = :uid
        ORDER BY id DESC
        LIMIT 1
    """), {"uid": user_id}).fetchone()

    if cur and cur.is_premium and cur.expires_at:
        exp = _to_aware_utc(cur.expires_at)
        if exp and exp > _now_utc():
            raise ValueError("El usuario ya cuenta con una suscripción PRO activa.")

    now = _now_utc()
    uid = int(user_id)
    pid = (product_id or "").strip()

    allowed_products = {
        "cm_prueba", "cm_prueba_2", "cm_prueba_3", "cm_prueba_4", "cm_prueba_5",
        "cms_suscripcion", "cml_suscripcion", "cm_suscripcion", "cmu_suscripcion",
    }

    if pid not in allowed_products:
        raise ValueError(f"Producto no permitido para activación manual: {pid}")

    # Busca (o crea) la suscripción PRO del usuario
    sub: Optional[UserSubscription] = (
        UserSubscription.query
        .filter_by(user_id=uid, entitlement="pro")
        .first()
    )
    if not sub:
        sub = UserSubscription(user_id=uid, entitlement="pro")

    # Tomamos la expiración actual si existe
    current_end = _to_aware_utc(
        _get_attr(sub, ["expires_at", "current_period_end"])
    )

    # Si todavía tiene una PRO vigente, extendemos desde esa fecha.
    # Si ya está vencida o no tiene fecha, empezamos desde ahora.
    base_start = current_end if (current_end and current_end > now) else now
    period_start = base_start
    expiry_dt = base_start + timedelta(days=int(days))

    # ==== CÁLCULO DEL PRECIO PARA COMISIÓN (USANDO CATÁLOGO LOCAL) ====
    price_micros, currency = _price_from_catalog(pid, default_currency="COP")

    # ==== TOKEN SINTÉTICO PARA ESTA ACTIVACIÓN MANUAL ====
    synthetic_token = f"manual-{uid}-{int(period_start.timestamp())}"
    synthetic_order_id = f"manual-{uid}-{int(expiry_dt.timestamp())}"

    # Estado lógico: PRO activa, sin auto-renovación
    sub.status = "active"
    _set_attr(sub, ["is_premium", "is_active"], True)
    _set_attr(sub, ["period_start", "current_period_start"], period_start)
    _set_attr(sub, ["expires_at", "current_period_end"], expiry_dt)

    if hasattr(sub, "auto_renewing"):
        sub.auto_renewing = False

    # Marca el origen/producto para referencia
    _set_attr(sub, ["platform"], "manual_offline")
    _set_attr(sub, ["product_id", "last_product_id"], pid)
    _set_attr(sub, ["last_sync_at"], now)

    # 👈 IMPORTANTE: asegurar que purchase_token NO sea NULL
    _set_attr(sub, ["purchase_token"], synthetic_token)

    db.session.add(sub)
    db.session.flush()

    # La activación y la comisión se guardan juntas: las dos o ninguna
    if price_micros > 0:
        register_referral_commission(
            referred_user_id=uid,
            product_id=pid,
            amount_micros=price_micros,
            currency_code=currency,
            purchase_token=synthetic_token,
            order_id=synthetic_order_id,
            source="manual_offline",
            event_time=period_start,  # datetime aware UTC
            commit=False,
        )
    db.session.commit()

    # Opcional: maturar comisiones después de un pago manual (igual que en sync_purchase)
    try:
        from app.services.referrals.payouts_service import mature_commissions
        mature_commissions()
    except Exception as _e:
        _log_event("mature_err_manual", err=str(_e))

    return {
        "ok": True,
        "userId": uid,
        "entitlement": "pro",
        "isPremium": True,
        "status": "active",
        "expiresAt": expiry_dt.isoformat(),
        "since": period_start.isoformat(),
        "autoRenewing": False,
        "productId": pid,
        "source": "manual_offline",
    }

_NO_EXPIRY = datetime(2099, 12, 31, tzinfo=timezone.utc)


def admin_set_plan(
    user_id: int,
    product_id: str,
    days: Optional[int] = None,
    indefinite: bool = False,
) -> Dict[str, Any]:
    """
    Fija el plan de un usuario por decisión del administrador (corrige, sube o
    baja el plan aunque ya tenga uno vigente). NO genera comisión de referido.

    - indefinite=True -> sin vencimiento (31/12/2099).
    - days -> vence en `days` días desde ahora.
    """
    uid = int(user_id)
    pid = (product_id or "").strip()
    if pid not in {
        "cm_prueba_2", "cm_prueba_3", "cm_prueba_4", "cm_prueba_5",
        "cms_suscripcion", "cml_suscripcion", "cm_suscripcion", "cmu_suscripcion",
    }:
        raise ValueError(f"Producto no permitido: {pid}")

    now = _now_utc()
    if indefinite:
        expiry_dt = _NO_EXPIRY
    else:
        expiry_dt = now + timedelta(days=max(1, min(int(days or 30), 3660)))

    sub: Optional[UserSubscription] = (
        UserSubscription.query
        .filter_by(user_id=uid, entitlement="pro")
        .first()
    )
    if not sub:
        sub = UserSubscription(user_id=uid, entitlement="pro")

    sub.status = "active"
    _set_attr(sub, ["is_premium", "is_active"], True)
    _set_attr(sub, ["period_start", "current_period_start"], now)
    _set_attr(sub, ["expires_at", "current_period_end"], expiry_dt)
    if hasattr(sub, "auto_renewing"):
        sub.auto_renewing = False
    _set_attr(sub, ["platform"], "admin_override")
    _set_attr(sub, ["product_id", "last_product_id"], pid)
    _set_attr(sub, ["last_sync_at"], now)
    _set_attr(sub, ["purchase_token"], f"admin-{uid}-{int(now.timestamp())}")

    db.session.add(sub)
    db.session.commit()
    _log_event("admin_set_plan", user_id=uid, product_id=pid, indefinite=indefinite)

    plan, _ = _infer_plan_from_product_id(pid)
    return {
        "ok": True,
        "userId": uid,
        "plan": plan,
        "productId": pid,
        "status": "active",
        "expiresAt": expiry_dt.isoformat(),
        "indefinite": bool(indefinite),
    }


class PurchaseOwnedByOtherUser(Exception):
    """El purchaseToken ya está vinculado a la suscripción de otro usuario."""


def _owner_of_purchase_token(purchase_token: str) -> Optional[int]:
    if not purchase_token:
        return None
    row = (
        UserSubscription.query
        .filter(UserSubscription.purchase_token == purchase_token)
        .order_by(UserSubscription.id.desc())
        .first()
    )
    return int(row.user_id) if row is not None else None


APP_PACKAGE = "com.tuempresa.base_app"


def _safe_package(requested: str | None) -> str:
    """Solo la app propia: una compra de otra aplicación no activa nada aquí."""
    configured = (os.environ.get("GOOGLE_PLAY_PACKAGE_NAME") or "").strip()
    if requested and requested in (configured, APP_PACKAGE):
        return requested
    return configured or APP_PACKAGE


_PURCHASE_SCHEMA = (
    """
    CREATE TABLE IF NOT EXISTS purchase_token_owners (
        purchase_token TEXT PRIMARY KEY,
        user_id        INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
    )
    """,
    # Las compras ya registradas conservan su dueño (la más antigua gana)
    """
    INSERT INTO purchase_token_owners (purchase_token, user_id)
    SELECT DISTINCT ON (purchase_token) purchase_token, user_id
    FROM (
        SELECT purchase_token, referred_user_id AS user_id, event_time AS at
          FROM referral_commissions
         WHERE source = 'google_play' AND purchase_token NOT LIKE '%#uso-%'
        UNION ALL
        SELECT purchase_token, user_id, created_at
          FROM user_subscriptions WHERE platform = 'google_play'
    ) seen
    WHERE purchase_token <> ''
      AND EXISTS (SELECT 1 FROM users u WHERE u.id = seen.user_id)
    ORDER BY purchase_token, at
    ON CONFLICT DO NOTHING
    """,
)


def ensure_purchase_schema(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                conn.execute(text("SELECT pg_advisory_xact_lock(7332)"))
                for sql in _PURCHASE_SCHEMA:
                    conn.exec_driver_sql(sql.replace("%", "%%"))
        except Exception:
            app.logger.exception("ensure_purchase_schema failed")


def _claim_purchase_token(purchase_token: str, user_id: int) -> None:
    db.session.execute(text("""
        INSERT INTO purchase_token_owners (purchase_token, user_id)
        VALUES (:t, :u) ON CONFLICT (purchase_token) DO NOTHING
    """), {"t": purchase_token, "u": user_id})
    owner = db.session.execute(text(
        "SELECT user_id FROM purchase_token_owners WHERE purchase_token = :t"),
        {"t": purchase_token}).scalar()
    if int(owner) != int(user_id):
        db.session.rollback()
        _log_event("subs_sync_token_owned", user_id=user_id, owner=owner)
        raise PurchaseOwnedByOtherUser()


def sync_purchase(
    user_id: int,
    product_id: str,
    purchase_id: str,
    verification_data: str,  # purchaseToken / serverVerificationData
    package_name: str | None = None, 
) -> Dict[str, Any]:
    """
    Valida/acepta la compra y activa/renueva la suscripción PRO.

    TODO producción: verificar con Google Play Developer API (Subscriptions v2)
    y usar los tiempos reales devueltos por Google.
    Por ahora (DEV): calculamos un periodo DEMO de 30 días.
    """
    now = _now_utc()

    sub: Optional[UserSubscription] = (
        UserSubscription.query
        .filter_by(user_id=int(user_id), entitlement="pro")
        .first()
    )
    if not sub:
        sub = UserSubscription(user_id=int(user_id), entitlement="pro")

    # === VALIDACIÓN REAL CON GOOGLE (sustituye el bloque DEMO) ===
    package_name = _safe_package(package_name)
    purchase_token = (verification_data or '').strip()
    if purchase_token.startswith('gp:'):
        purchase_token = purchase_token[3:]

    # Una compra real de Google Play solo puede activar UNA cuenta.
    # Sin esto, un mismo pago se podía compartir con cuentas ilimitadas.
    owner = _owner_of_purchase_token(purchase_token)
    if owner is not None and owner != int(user_id):
        _log_event("subs_sync_token_owned", user_id=user_id, owner=owner)
        raise PurchaseOwnedByOtherUser()


    _log_event("subs_sync_start", user_id=user_id, product_id=product_id)
    # cliente Android Publisher con el service account (lee GOOGLE_CREDENTIALS_JSON)
    service = build_android_publisher()

    # Suscripciones modernas: SubscriptionsV2
    try:
        gp = service.purchases().subscriptionsv2().get(
            packageName=package_name,
            token=purchase_token,
        ).execute()
    except HttpError as e:
        try:
            content = e.content.decode('utf-8', 'ignore') if hasattr(e, 'content') else str(e)
        except Exception:
            content = str(e)
        _log_event("subs_sync_http_error", user_id=user_id, status=getattr(e, "status_code", None), content=content)
        SUBS_SYNC_ERR.inc()
        raise Exception(f'Google Play API error: {getattr(e, "status_code", "HTTP")} {content}')


    # Extrae datos clave
    line_items = gp.get('lineItems', [])
    if not line_items:
        _log_event("subs_sync_bad_response", user_id=user_id, reason="no_lineItems")
        SUBS_SYNC_ERR.inc()
        raise Exception('Google Play: respuesta sin lineItems')

    _claim_purchase_token(purchase_token, int(user_id))
    li = _pick_line_item(line_items)

    # Intenta tomar el inicio de línea desde Google (v2 puede venir en ms o RFC3339)
    start_raw = li.get('startTime') or li.get('startTimeMillis') or gp.get('startTime')
    period_start = _parse_gp_time(start_raw)
    if not period_start:
        prev_end = _to_aware_utc(getattr(sub, "current_period_end", None))
        period_start = prev_end if (prev_end and prev_end > now) else now

    # Expiración (ms o RFC3339)
    expiry_raw = li.get('expiryTime') or (gp.get('latestOrder') or {}).get('expiryTime')
    expiry_dt = _parse_gp_time(expiry_raw)
    if not expiry_dt:
        _log_event("subs_sync_bad_response", user_id=user_id, reason="no_expiryTime_valid", raw=expiry_raw)
        SUBS_SYNC_ERR.inc()
        raise Exception('Google Play: sin expiryTime válido en la respuesta')


    # ---- Estado + autorrenovación (V2): autoRenewing viene en el line item ----
    state_raw = (gp.get('subscriptionState') or '').upper()
    auto_ren = li.get('autoRenewing')  # True/False/None

    product_id_gp = li.get('productId') or (gp.get('latestOrder') or {}).get('productId') or ""

    status_str, is_premium_flag = _decide_status(state_raw, auto_ren, expiry_dt)

    # Otra compra sin cobro (pendiente, vieja o vencida) no pisa un plan vigente
    current_end = _to_aware_utc(sub.expires_at) if sub.id else None
    if (not is_premium_flag and sub.id and sub.purchase_token != purchase_token
            and sub.is_premium and current_end and current_end > now):
        db.session.commit()  # la compra queda anotada a nombre de su dueño
        _log_event("subs_sync_ignored", user_id=user_id, state=state_raw)
        return {
            "ok": True,
            "userId": int(user_id),
            "entitlement": "pro",
            "isPremium": True,
            "status": sub.status,
            "expiresAt": current_end.isoformat(),
            "since": None,
            "autoRenewing": bool(sub.auto_renewing),
        }

    sub.status = status_str
    _set_attr(sub, ["is_premium", "is_active"], is_premium_flag)  # compat
    _set_attr(sub, ["period_start", "current_period_start"], period_start)
    _set_attr(sub, ["expires_at", "current_period_end"], expiry_dt)
    sub.auto_renewing = bool(auto_ren) if auto_ren is not None else False

    # info de catálogo/ID + token + plataforma + sello de sincronización
    _set_attr(sub, ["platform"], "google_play")
    _set_attr(sub, ["product_id", "last_product_id"], product_id_gp or product_id)
    if hasattr(sub, "purchase_token"):
        sub.purchase_token = purchase_token or getattr(sub, "purchase_token", None)
    _set_attr(sub, ["last_sync_at"], _now_utc())

    if user_id:
        _credit_google_purchase(
            user_id=int(user_id), gp=gp, line=li, product_id=product_id_gp,
            purchase_token=purchase_token, expiry_dt=expiry_dt)

    sub.last_purchase_id = purchase_id or getattr(sub, "last_purchase_id", None)
    sub.last_product_id = product_id_gp or product_id or getattr(sub, "last_product_id", None)

    if hasattr(sub, "purchase_token"):
        sub.purchase_token = purchase_token or getattr(sub, "purchase_token", None)

    db.session.add(sub)
    db.session.commit()
    _log_event("subs_sync_ok", user_id=user_id, product_id=product_id, status=status_str, expires_at=expiry_dt.isoformat())

    try:
        from app.services.referrals.payouts_service import mature_commissions
        mature_commissions()
    except Exception as _e:
        _log_event("mature_err", err=str(_e))

    SUBS_SYNC_OK.inc()

    return {
        "ok": True,
        "userId": int(user_id),
        "entitlement": "pro",
        "isPremium": bool(is_premium_flag),
        "status": status_str,
        "expiresAt": expiry_dt.isoformat(),
        "since": period_start.isoformat(),
        "autoRenewing": bool(auto_ren) if auto_ren is not None else False,
    }

def rtdn_handle(purchase_token: str, package_name: str | None = None,
                notification_type: int | str | None = None, trusted: bool = False,
                voided_order_id: str | None = None) -> Dict[str, Any]:
    """Maneja una notificación en tiempo real (RTDN)."""
    RTDN_RCVD.inc()
    _log_event("rtdn_received", package_name=package_name, notification_type=notification_type, trusted=trusted)

    # ✅ Si Google avisa REVOKED (12), rechaza comisiones y termina
    try:
        code = int(str(notification_type)) if notification_type is not None else None
    except Exception:
        code = None

    # Revocada (12) o compra anulada: solo si Pub/Sub viene verificado
    if (code == 12 or voided_order_id) and trusted:
        try:
            from app.services.referrals.payouts_service import reject_commissions_for_token
            rejected = reject_commissions_for_token(purchase_token, voided_order_id)
            _log_event("rtdn_refund_rejected", purchase_token=purchase_token, rejected=rejected)
            owner = _owner_of_purchase_token(purchase_token)
            if owner is not None:
                try:
                    sync_purchase(owner, "", "", purchase_token, package_name=package_name)
                except Exception as e:
                    db.session.rollback()
                    _log_event("rtdn_refund_resync_err", err=str(e))
            return {"ok": True, "refund": True, "rejected": rejected}
        except Exception as e:
            db.session.rollback()
            RTDN_ERR.inc()
            _log_event("rtdn_refund_err", purchase_token=purchase_token, err=str(e))
            # La ruta responde con error para que Google vuelva a enviarlo
            return {"ok": False, "refund": True, "err": str(e)}

    # 🔁 Para cualquier otro tipo, seguimos con la reconciliación normal
    # La notificación se aplica al dueño real del token (antes se usaba user_id=0)
    owner = _owner_of_purchase_token(purchase_token)
    if owner is None:
        _log_event("rtdn_unknown_token")
        return {"ok": True, "skipped": "unknown_token"}

    try:
        result = sync_purchase(
            user_id=owner,
            product_id="",
            purchase_id="",
            verification_data=purchase_token,
            package_name=package_name,
        )
        _log_event("rtdn_processed", purchase_token=purchase_token)
        return result
    except Exception as e:
        RTDN_ERR.inc()
        _log_event("rtdn_handle_err", purchase_token=purchase_token, err=str(e))
        return {"ok": False, "err": str(e)}

def reconcile_subscriptions(batch_size: int = 100, days_ahead: int = 2) -> Dict[str, Any]:
    _log_event("reconcile_start", batch_size=batch_size, days_ahead=days_ahead)
    """
    Recorre suscripciones cercanas a expirar o en estados inestables y las revalida contra Google.
    - Selecciona: status en ('on_hold','grace','active') o expirando en <= days_ahead días.
    - Usa purchase_token para reconsultar SubscriptionsV2 y actualiza la DB.
    - Omite tokens manuales (manual-*); esos se gestionan con expire_all_stale.
    Devuelve un pequeño resumen.
    """
    # 1) Primero expirar en lote todas las suscripciones (manuales + GP) que ya vencieron
    expired_stale = expire_all_stale()
    _log_event("reconcile_expired_stale", count=expired_stale)

    now = _now_utc()
    pkg = os.environ.get('GOOGLE_PLAY_PACKAGE_NAME', '')
    service = build_android_publisher()
    end_field = UserSubscription.expires_at

    q = (
        UserSubscription.query
        .filter(
            or_(
                UserSubscription.status.in_(('on_hold', 'grace', 'active', 'canceled')),
                end_field <= (now + timedelta(days=days_ahead))
            )
        )
        .order_by(end_field.asc().nullslast())
        .limit(batch_size)
    )

    checked = 0
    updated = 0
    skipped = 0
    errors = 0

    for sub in q.all():
        checked += 1

        token = getattr(sub, "purchase_token", None)
        if not token or token.startswith("manual-"):
            # Suscripciones manuales no tienen token real de Google Play.
            # Ya fueron expiradas por expire_all_stale() si correspondía.
            skipped += 1
            continue

        package_name = pkg or APP_PACKAGE

        try:
            gp = service.purchases().subscriptionsv2().get(
                packageName=package_name,
                token=token,
            ).execute()

            line_items = gp.get('lineItems', [])
            if not line_items:
                skipped += 1
                continue

            li = _pick_line_item(line_items)

            # start
            start_raw = li.get('startTime') or li.get('startTimeMillis') or gp.get('startTime')
            period_start = _parse_gp_time(start_raw)
            if not period_start:
                prev_end = _to_aware_utc(getattr(sub, "current_period_end", None))
                period_start = prev_end if (prev_end and prev_end > now) else now

            expiry_raw = li.get('expiryTime') or (gp.get('latestOrder') or {}).get('expiryTime')
            expiry_dt = _parse_gp_time(expiry_raw)
            if not expiry_dt:
                skipped += 1
                continue

            # ---- state + autorenovación (V2) ----
            state_raw = (gp.get('subscriptionState') or '').upper()
            auto_ren = li.get('autoRenewing')  # True/False/None

            status_str, is_premium_flag = _decide_status(state_raw, auto_ren, expiry_dt)

            sub.status = status_str
            _set_attr(sub, ["is_premium", "is_active"], is_premium_flag)
            _set_attr(sub, ["period_start", "current_period_start"], period_start)
            _set_attr(sub, ["expires_at", "current_period_end"], expiry_dt)
            sub.auto_renewing = bool(auto_ren) if auto_ren is not None else False
            _set_attr(sub, ["last_sync_at"], _now_utc())

            product_id_gp = li.get('productId') or (gp.get('latestOrder') or {}).get('productId') or ""
            if sub.user_id:
                _credit_google_purchase(
                    user_id=int(sub.user_id), gp=gp, line=li, product_id=product_id_gp,
                    purchase_token=token, expiry_dt=expiry_dt)

            db.session.add(sub)
            updated += 1
            RECONCILE_UPD.inc()
        except Exception:
            RECONCILE_ERR.inc()
            errors += 1
            continue

    db.session.commit()
    _log_event("reconcile_done", checked=checked, updated=updated, skipped=skipped, errors=errors)
    
    try:
        from app.services.referrals.payouts_service import mature_commissions
        mature_commissions()
    except Exception as _e:
        _log_event("mature_err", err=str(_e))

    return {
        "checked": checked,
        "updated": updated,
        "skipped": skipped,
        "errors": errors,
    }

def backfill_commissions(limit: int = 1000) -> Dict[str, Any]:
    """
    BACKFILL OFFLINE (sin Google):
    Recorre suscripciones existentes y crea comisiones faltantes en referral_commissions.
    Idempotente por (referred_user_id, product_id, purchase_token, order_id).

    Solo paga si el usuario tiene relación en 'referrals' (no basta con registrarse).
    Esto es SOLO para histórico; las compras nuevas se acreditan con datos reales
    desde sync_purchase/reconcile_subscriptions.
    """
    from app.subscriptions.models import UserSubscription

    # ====== PRECIOS PARA BACKFILL ======
    # 60.000 COP y 20.000 COP en micros
    DEFAULT_PRICE_MICROS = 20_000_000_000  # fallback mínimo

    PRICE_BY_PRODUCT = {
        "cm_prueba":       0,                # gratis, sin comisión
        "cms_suscripcion": 10_000_000_000,
        "cml_suscripcion": 20_000_000_000,
        "cm_suscripcion":  60_000_000_000,
        "cmu_suscripcion": 100_000_000_000,
    }



    checked = 0
    credited = 0
    skipped = 0
    errors = 0

    q = (
        UserSubscription.query
        .order_by(UserSubscription.id.asc())
        .limit(limit)
    )

    for sub in q.all():
        checked += 1
        try:
            user_id = int(getattr(sub, "user_id", 0) or 0)
            if not user_id:
                skipped += 1
                continue

            product_id = getattr(sub, "last_product_id", None) or ""
            if not product_id:
                skipped += 1
                continue

            # Si tu modelo ya guarda el monto en micros, úsalo; si no, usa el mapa
            amount_micros = getattr(sub, "amount_micros", None)
            if amount_micros is None:
                amount_micros = PRICE_BY_PRODUCT.get(product_id)

            # Si no tenemos precio (producto desconocido), NO generamos comisión
            if not isinstance(amount_micros, int) or amount_micros <= 0:
                skipped += 1
                continue


            currency = "COP"
            token = getattr(sub, "purchase_token", None) or f"local-{sub.id}"
            order_id = getattr(sub, "last_purchase_id", None) or f"backfill-{sub.id}"
            event_time = getattr(sub, "current_period_start", None)
            event_time = _to_aware_utc(event_time)

            if db.session.execute(text(
                "SELECT 1 FROM referral_commissions WHERE referred_user_id = :u "
                "AND purchase_token = :t LIMIT 1"), {"u": user_id, "t": token}).first():
                skipped += 1
                continue

            ok = register_referral_commission(
                referred_user_id=user_id,
                product_id=product_id,
                amount_micros=int(amount_micros),
                currency_code=currency,
                purchase_token=token,
                order_id=order_id,
                source="backfill_local",
                event_time=event_time,
            )
            if ok:
                credited += 1
            else:
                # ya existía o el usuario no tiene referrer
                skipped += 1

        except Exception:
            errors += 1
            continue

    db.session.commit()
    return {
        "processed": checked,
        "credited": credited,
        "skipped": skipped,
        "errors": errors,
    }
