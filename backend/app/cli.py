# app/cli.py
import click
from app.services.referrals.payouts_service import mature_commissions

def register_cli(app):
    @app.cli.command("cleanup-duplicate-selections")
    @click.option("--digits", type=int, default=None,
                  help="Limita a un tipo de juego (2, 3, 4 o 5).")
    @click.option("--apply", "apply_changes", is_flag=True,
                  help="Borra de verdad. Sin esta opción solo muestra.")
    def cleanup_duplicate_selections_cmd(digits, apply_changes):
        """Por usuario y tipo de juego, conserva la PRIMERA selección en un juego
        sin ganador y elimina las que hizo en otros juegos sin ganador."""
        with app.app_context():
            from sqlalchemy import text
            from app.db.database import db

            rows = db.session.execute(text("""
                WITH sel AS (
                    SELECT gn.taken_by AS uid,
                           COALESCE(g.digits, 3) AS digits,
                           g.id AS game_id,
                           g.state_id,
                           MIN(gn.taken_at) AS first_taken,
                           ARRAY_AGG(gn.number ORDER BY gn.position) AS numbers
                    FROM game_numbers gn
                    JOIN games g ON g.id = gn.game_id
                    WHERE g.winning_number IS NULL
                      AND (CAST(:digits AS INTEGER) IS NULL
                           OR COALESCE(g.digits, 3) = :digits)
                    GROUP BY gn.taken_by, COALESCE(g.digits, 3), g.id, g.state_id
                ), ranked AS (
                    SELECT sel.*,
                           ROW_NUMBER() OVER w AS rn,
                           FIRST_VALUE(game_id) OVER w AS kept_game_id,
                           FIRST_VALUE(numbers) OVER w AS kept_numbers
                    FROM sel
                    WINDOW w AS (PARTITION BY uid, digits ORDER BY first_taken, game_id)
                )
                SELECT r.uid, u.name, r.digits, r.kept_game_id, r.kept_numbers,
                       r.game_id, r.state_id, r.numbers, r.first_taken
                FROM ranked r
                JOIN users u ON u.id = r.uid
                WHERE r.rn > 1
                ORDER BY r.digits, r.uid, r.game_id
            """), {"digits": digits}).fetchall()

            if not rows:
                click.echo("No hay selecciones duplicadas.")
                return

            for uid, name, d, kept_gid, kept_nums, gid, state_id, nums, taken in rows:
                click.echo(
                    f"user {uid} ({name}) | {d} cifras | "
                    f"CONSERVA juego #{kept_gid} {list(kept_nums)} | "
                    f"ELIMINA juego #{gid} {list(nums)} (reservado {taken})"
                )
                if state_id != 1:
                    click.echo(
                        f"  AVISO: el juego #{gid} ya está cerrado; "
                        "quedará con cupos vacíos. Revísalo."
                    )

            click.echo(f"Total selecciones a eliminar: {len(rows)}")

            if not apply_changes:
                db.session.rollback()
                click.echo("Simulación: no se borró nada. Usa --apply para borrar.")
                return

            deleted = 0
            for r in rows:
                res = db.session.execute(text("""
                    DELETE FROM game_numbers
                    WHERE game_id = :gid AND taken_by = :uid
                """), {"gid": r[5], "uid": r[0]})
                deleted += res.rowcount or 0
            db.session.commit()
            click.echo(f"Listo: {deleted} números eliminados.")

    @app.cli.command("mature-commissions")
    @click.option("--minutes", type=int, default=None,
                  help="Override de ventana en minutos (QA/Staging). Si se setea, ignora --days.")
    @click.option("--days", type=int, default=None,
                  help="Ventana en días (Producción).")
    def mature_commissions_cmd(minutes, days):
        """Promueve comisiones pending → available según event_time.
        También expira suscripciones vencidas (corre cada 5 min vía Railway cron)."""
        with app.app_context():
            # Expirar suscripciones vencidas en cada ejecución del cron
            try:
                from app.subscriptions.service import expire_all_stale
                expired = expire_all_stale()
                if expired:
                    click.echo(f"EXPIRE STALE SUBS: {expired} suscripciones expiradas")
            except Exception as e:
                click.echo(f"EXPIRE STALE SUBS error: {e}", err=True)

            updated = mature_commissions(minutes=minutes, days=days)
            click.echo(f"MATURE COMMISSIONS updated: {updated}")
