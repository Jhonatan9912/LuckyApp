# app/services/admin/admin_service.py
from flask import current_app
from sqlalchemy import text
from app.db.database import db


def get_lottery_dashboard_summary():
    total_users = db.session.execute(text("SELECT COUNT(*) FROM users WHERE deleted_at IS NULL")).scalar() or 0

    # Juegos activos: sin ganador (el abierto de cada modalidad y los llenos
    # que esperan sorteo)
    try:
        active_games = db.session.execute(text("""
            SELECT COUNT(*) FROM games g
            WHERE g.winning_number IS NULL
              AND (g.state_id = 1 OR EXISTS (
                  SELECT 1 FROM game_numbers gn WHERE gn.game_id = g.id))
        """)).scalar() or 0
    except Exception:
        db.session.rollback()
        active_games = 0

    # El juego Gold abierto también es un juego activo
    try:
        from app.services.gold.gold_service import open_games_count
        active_games += open_games_count()
    except Exception:
        db.session.rollback()
        current_app.logger.exception("dashboard: no se pudo contar Gold")

    # 👇 jugadores = COUNT DISTINCT (game_id, taken_by) en game_numbers
    try:
        players_count = db.session.execute(text("""
            SELECT COUNT(*) FROM (
                SELECT gn.game_id, gn.taken_by
                FROM game_numbers gn
                -- Si quisieras contar SOLO juegos activos, descomenta la línea de abajo:
                -- JOIN games g ON g.id = gn.game_id AND g.state_id = 1
                GROUP BY gn.game_id, gn.taken_by
            ) t
        """)).scalar() or 0
    except Exception:
        db.session.rollback()
        players_count = 0

    tickets_today = 0
    revenue_ytd = 0.0
    sales_by_month = []
    revenue_by_month = []
    latest_sales = []

    latest_users = db.session.execute(text("""
        SELECT id, name, phone, public_code, role_id
        FROM users
        WHERE deleted_at IS NULL
        ORDER BY id DESC
        LIMIT 5
    """)).mappings().all()
    latest_users = [dict(r) for r in latest_users]

    return {
        "kpis": {
            "users": int(total_users),
            "total_users": int(total_users),

            "games": int(active_games),
            "total_games": int(active_games),

            "players": int(players_count),
            "total_players": int(players_count),

            "tickets_today": int(tickets_today),
            "revenue_ytd": float(revenue_ytd),
        },
        "sales_by_month": sales_by_month,
        "revenue_by_month": revenue_by_month,
        "latest_users": latest_users,
        "latest_sales": latest_sales,
    }
