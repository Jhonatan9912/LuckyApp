"""
Modalidades abiertas: el administrador decide qué se juega y las demás quedan
bloqueadas para reservar. Solo se guardan las bloqueadas (por defecto, ninguna).
"""
from typing import Any, List

from sqlalchemy import text

from app.db.database import db

MODES = {"gold": "Gold", "2": "2 cifras", "3": "3 cifras", "4": "4 cifras",
         "5": "Quinta"}


def ensure_modes_schema(app) -> None:
    with app.app_context():
        try:
            with db.engine.begin() as conn:
                conn.execute(text("SELECT pg_advisory_xact_lock(7333)"))
                conn.execute(text(
                    "CREATE TABLE IF NOT EXISTS closed_play_modes "
                    "(mode TEXT PRIMARY KEY)"))
        except Exception:
            app.logger.exception("ensure_modes_schema failed")


def open_modes() -> List[str]:
    closed = set(db.session.execute(
        text("SELECT mode FROM closed_play_modes")).scalars().all())
    return [m for m in MODES if m not in closed]


def closed_message(mode: Any) -> str | None:
    """None si se puede jugar; si no, el texto para el jugador."""
    key = str(mode)
    available = open_modes()
    if key in available:
        return None
    playing = ", ".join(MODES[m] for m in available) or "ninguna modalidad"
    return f"{MODES.get(key, key)} está bloqueado. Ahora se juega: {playing}."


def set_open_modes(value: Any) -> List[str]:
    if (not isinstance(value, list) or not value
            or any(not isinstance(m, str) or m not in MODES for m in value)):
        raise ValueError("Elige al menos una modalidad válida.")
    db.session.execute(text("SELECT pg_advisory_xact_lock(7333)"))
    db.session.execute(text("DELETE FROM closed_play_modes"))
    for mode in MODES:
        if mode not in value:
            db.session.execute(text(
                "INSERT INTO closed_play_modes (mode) VALUES (:m)"), {"m": mode})
    db.session.commit()
    return open_modes()
