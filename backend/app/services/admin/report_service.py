# app/services/admin/report_service.py
"""Reporte PDF de los juegos activos (sin ganador y con números reservados)."""
from datetime import datetime, timedelta, timezone
from io import BytesIO
from typing import Any, Dict, List, Optional

from reportlab.lib import colors
from reportlab.lib.pagesizes import letter
from reportlab.lib.styles import getSampleStyleSheet
from reportlab.platypus import (
    PageBreak, Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle,
)

_COLOMBIA = timezone(timedelta(hours=-5))

# La cuadrícula completa solo es legible hasta 3 cifras (1.000 números)
_MAX_GRID_DIGITS = 3


def list_active_games(conn, game_id: Optional[int] = None) -> List[Dict[str, Any]]:
    with conn.cursor() as cur:
        cur.execute("""
            SELECT g.id,
                   COALESCE(g.digits, 3),
                   COALESCE(l.name, g.lottery_name, ''),
                   g.scheduled_date,
                   g.scheduled_time,
                   COUNT(gn.id),
                   COUNT(DISTINCT gn.taken_by)
            FROM public.games g
            JOIN public.game_numbers gn ON gn.game_id = g.id
            LEFT JOIN public.lotteries l ON l.id = g.lottery_id
            WHERE g.winning_number IS NULL
              AND (%(gid)s IS NULL OR g.id = %(gid)s)
            GROUP BY g.id, l.name
            ORDER BY g.id
        """, {"gid": game_id})
        rows = cur.fetchall()

    return [{
        "id": int(r[0]),
        "digits": int(r[1]),
        "lottery": r[2] or "",
        "date": r[3].strftime("%d/%m/%Y") if r[3] else "",
        "time": _time_12h(r[4]) if r[4] else "",
        "reserved": int(r[5]),
        "players": int(r[6]),
    } for r in rows]


def _time_12h(value) -> str:
    suffix = "a. m." if value.hour < 12 else "p. m."
    return f"{value.hour % 12 or 12}:{value.minute:02d} {suffix}"


def _fmt(number: int, digits: int) -> str:
    text = str(number).zfill(digits)
    return f"{text[:4]}-{text[4]}" if digits == 5 else text


def _thousands(value: int) -> str:
    return f"{value:,}".replace(",", ".")


def _game_data(conn, game: Dict[str, Any]) -> Dict[str, Any]:
    digits = game["digits"]
    with conn.cursor() as cur:
        cur.execute(
            "SELECT number, taken_by FROM public.game_numbers WHERE game_id = %(gid)s",
            {"gid": game["id"]},
        )
        rows = cur.fetchall()
        cur.execute("""
            SELECT number FROM public.number_holds
            WHERE digits = %(d)s AND expires_at > NOW()
        """, {"d": digits})
        held = [int(r[0]) for r in cur.fetchall()]

    numbers = [int(r[0]) for r in rows]
    per_player: Dict[int, int] = {}
    for _, user_id in rows:
        per_player[user_id] = per_player.get(user_id, 0) + 1

    taken = set(numbers)
    capacity = 10 ** digits
    return {
        "numbers": sorted(taken),
        "total": len(numbers),
        "distinct": len(taken),
        "repeated": len({n for n in taken if numbers.count(n) > 1})
        if len(taken) != len(numbers) else 0,
        "players": len(per_player),
        "not_five": sum(1 for c in per_player.values() if c != 5),
        "out_of_range": sum(1 for n in numbers if n < 0 or n >= capacity),
        "held": len(held),
        "clashes": len(taken.intersection(held)),
        "capacity": capacity,
        "free_count": capacity - sum(1 for n in taken if 0 <= n < capacity),
    }


def _base_style():
    return [("GRID", (0, 0), (-1, -1), 0.5, colors.grey),
            ("FONTSIZE", (0, 0), (-1, -1), 11),
            ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
            ("TOPPADDING", (0, 0), (-1, -1), 5),
            ("BOTTOMPADDING", (0, 0), (-1, -1), 7)]


def _game_story(game: Dict[str, Any], data: Dict[str, Any], today: str, st) -> list:
    digits = game["digits"]
    capacity = data["capacity"]
    label = "Quinta" if digits == 5 else f"{digits} cifras"

    if game["date"] and game["time"]:
        schedule = (f"Programado: {game['lottery'] or 'Lotería sin nombre'}, "
                    f"{game['date']}, {game['time']}")
    else:
        schedule = "Sorteo por programar."

    summary = [["Revisión", "Resultado"],
               ["Números reservados",
                f"{_thousands(data['total'])} de {_thousands(capacity)}"],
               ["Números distintos", _thousands(data["distinct"])],
               ["Números repetidos", str(data["repeated"])]]
    if data["not_five"] == 0:
        summary.append(["Jugadores (todos con exactamente 5 números)",
                        str(data["players"])])
    else:
        summary.append(["Jugadores", str(data["players"])])
        summary.append(["Jugadores sin 5 números exactos", str(data["not_five"])])
    summary += [
        [f"Números fuera del rango {_fmt(0, digits)} a {_fmt(capacity - 1, digits)}",
         str(data["out_of_range"])],
        ["Apartados temporalmente al consultar", str(data["held"])],
        ["Apartados que chocan con reservados", str(data["clashes"])],
        ["Números libres", _thousands(data["free_count"])],
    ]
    table = Table(summary, colWidths=[300, 150])
    table.setStyle(TableStyle(_base_style() + [
        ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#F3E3A3")),
        ("FONTNAME", (0, 0), (-1, 0), "Helvetica-Bold"),
    ]))

    story = [
        Paragraph(f"Revisión del juego #{game['id']} ({label})", st["Title"]),
        Paragraph(f"Consulta del {today} en la base de datos. Es una foto de ese "
                  "momento: los datos cambian con nuevas reservas.", st["Normal"]),
        Paragraph(_escape(schedule), st["Normal"]),
        Spacer(1, 12), table, Spacer(1, 16),
    ]

    taken = set(data["numbers"])
    if digits > _MAX_GRID_DIGITS:
        # Miles de números libres no caben: se listan los reservados
        story += [
            Paragraph(f"Números reservados ({_thousands(len(taken))})", st["Heading2"]),
            Paragraph(", ".join(_fmt(n, digits) for n in data["numbers"]), st["Normal"]),
            Spacer(1, 10),
            Paragraph("Todos los demás números de esta modalidad están libres.",
                      st["Normal"]),
        ]
        return story

    free = [n for n in range(capacity) if n not in taken]
    story += [
        Paragraph(f"Números libres ({len(free)})", st["Heading2"]),
        Paragraph(", ".join(_fmt(n, digits) for n in free) or "No quedan números libres.",
                  st["Normal"]),
        Spacer(1, 10),
        Paragraph("En verde: libres. En blanco: reservados.", st["Normal"]),
        Spacer(1, 6),
    ]
    grid = [[_fmt(r * 10 + c, digits) for c in range(10)]
            for r in range(capacity // 10)]
    marks = _base_style() + [("ALIGN", (0, 0), (-1, -1), "CENTER")]
    for n in free:
        cell = (n % 10, n // 10)
        marks += [("BACKGROUND", cell, cell, colors.HexColor("#9BE29B")),
                  ("FONTNAME", cell, cell, "Helvetica-Bold")]
    grid_table = Table(grid, colWidths=[45] * 10)
    grid_table.setStyle(TableStyle(marks))
    story.append(grid_table)
    return story


def _escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def build_games_report(conn, games: List[Dict[str, Any]]) -> bytes:
    """Un PDF con el reporte de cada juego; cada uno empieza en página nueva."""
    today = datetime.now(_COLOMBIA).strftime("%d/%m/%Y")
    st = getSampleStyleSheet()
    out = BytesIO()
    title = (f"Revisión del juego #{games[0]['id']}" if len(games) == 1
             else "Revisión de juegos activos")
    doc = SimpleDocTemplate(out, pagesize=letter, title=title)

    story: list = []
    for index, game in enumerate(games):
        if index:
            story.append(PageBreak())
        story += _game_story(game, _game_data(conn, game), today, st)

    doc.build(story)
    return out.getvalue()
