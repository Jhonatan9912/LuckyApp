# app/services/admin/report_service.py
"""Reporte PDF de juegos (activos o cerrados) con números reservados."""
from datetime import datetime
from io import BytesIO
from typing import Any, Dict, List

from reportlab.lib import colors
from reportlab.lib.enums import TA_CENTER
from reportlab.lib.pagesizes import letter
from reportlab.lib.styles import ParagraphStyle
from reportlab.platypus import (
    CondPageBreak, KeepTogether, LongTable, PageBreak, Paragraph,
    SimpleDocTemplate, Spacer, Table, TableStyle,
)

from app.services.admin.report_data import (
    COLOMBIA, MAX_PENDING_LISTED, fmt_number, game_detail, holder_label,
    game_mode, is_winning, now_text, pending_title, thousands, winners_text,
    winning_title, game_name,
)

# La cuadrícula completa solo es legible hasta 3 cifras (1.000 números)
_MAX_GRID_DIGITS = 3
_MARGIN = 40
_WIDTH = letter[0] - 2 * _MARGIN

_NAVY = colors.HexColor("#14213D")
_GOLD = colors.HexColor("#D4AF37")
_INK = colors.HexColor("#1F2937")
_MUTED = colors.HexColor("#6B7280")
_LINE = colors.HexColor("#DDE1E7")
_ZEBRA = colors.HexColor("#F6F7F9")
_GREEN = colors.HexColor("#D3F0D6")
_ORANGE = colors.HexColor("#FDEBD0")  # números repetidos


def _style(name: str, size: float = 9, color=_INK, bold: bool = False, **kw):
    return ParagraphStyle(
        name, fontName="Helvetica-Bold" if bold else "Helvetica",
        fontSize=size, leading=size * 1.3, textColor=color, **kw)


_TEXT = _style("text")
_SMALL = _style("small", 8, _MUTED)
_STRONG = _style("strong", bold=True)
_HEAD = _style("head", 8.5, colors.white, True)
_SECTION = _style("section", 12.5, _NAVY, True)
_BANNER = _style("banner", 20, colors.white, True)
_BANNER_SUB = _style("banner_sub", 9.5, _GOLD)
_CARD_VALUE = _style("card_value", 17, _NAVY, True, alignment=TA_CENTER)
_CARD_LABEL = _style("card_label", 8, _MUTED, alignment=TA_CENTER)
_NUMBERS = _style("numbers", 10, bold=True)


def _escape(text: str) -> str:
    return str(text).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def _p(text, style=_TEXT) -> Paragraph:
    return Paragraph(_escape(text), style)


def _table(header, rows, widths, fills=None) -> LongTable:
    """
    Tabla con encabezado que se repite en cada página y filas alternadas.
    `fills` = {índice de fila (desde 0): color} para resaltar.
    """
    data = [[Paragraph(h, _HEAD) for h in header]] + rows
    marks = [
        ("BACKGROUND", (0, 0), (-1, 0), _NAVY),
        ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, _ZEBRA]),
        ("LINEBELOW", (0, 0), (-1, -1), 0.5, _LINE),
        ("BOX", (0, 0), (-1, -1), 0.5, _LINE),
        ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
        ("FONTNAME", (0, 1), (-1, -1), "Helvetica"),
        ("FONTSIZE", (0, 1), (-1, -1), 9),
        ("TEXTCOLOR", (0, 1), (-1, -1), _INK),
        ("TOPPADDING", (0, 0), (-1, -1), 4),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
    ]
    for row, color in (fills or {}).items():
        marks.append(("BACKGROUND", (0, row + 1), (-1, row + 1), color))
    table = LongTable(data, colWidths=widths, repeatRows=1)
    table.setStyle(TableStyle(marks))
    return table


def _section(title: str, note: str = "") -> list:
    """Título de sección; no se deja solo al final de una página."""
    bar = Table([[_p(title, _SECTION)]], colWidths=[_WIDTH])
    bar.setStyle(TableStyle([
        ("LINEBELOW", (0, 0), (-1, -1), 1.5, _GOLD),
        ("LEFTPADDING", (0, 0), (-1, -1), 0),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
    ]))
    story = [CondPageBreak(110), Spacer(1, 14), bar, Spacer(1, 6)]
    if note:
        story += [Paragraph(note, _SMALL), Spacer(1, 6)]
    return story


def _banner(title: str, subtitle: str) -> Table:
    table = Table([[_p(title, _BANNER)], [_p(subtitle, _BANNER_SUB)]],
                  colWidths=[_WIDTH])
    table.setStyle(TableStyle([
        ("BACKGROUND", (0, 0), (-1, -1), _NAVY),
        ("LINEBELOW", (0, -1), (-1, -1), 3, _GOLD),
        ("LEFTPADDING", (0, 0), (-1, -1), 16),
        ("TOPPADDING", (0, 0), (-1, 0), 14),
        ("BOTTOMPADDING", (0, -1), (-1, -1), 12),
    ]))
    return table


def _cards(items: list) -> Table:
    """Cifras principales en tarjetas: [(valor, etiqueta)]."""
    gap = 8
    card = (_WIDTH - gap * (len(items) - 1)) / len(items)
    values, labels, widths, marks = [], [], [], []
    for i, (value, label) in enumerate(items):
        if i:
            values.append("")
            labels.append("")
            widths.append(gap)
        column = len(values)
        values.append(_p(value, _CARD_VALUE))
        labels.append(_p(label, _CARD_LABEL))
        widths.append(card)
        marks += [("BACKGROUND", (column, 0), (column, 1), _ZEBRA),
                  ("LINEABOVE", (column, 0), (column, 0), 2, _GOLD)]
    table = Table([values, labels], colWidths=widths)
    table.setStyle(TableStyle(marks + [
        ("TOPPADDING", (0, 0), (-1, 0), 9),
        ("BOTTOMPADDING", (0, -1), (-1, -1), 9),
    ]))
    return table


def _held_numbers(conn, digits: int) -> List[int]:
    with conn.cursor() as cur:
        cur.execute("""
            SELECT number FROM public.number_holds
            WHERE digits = %(d)s AND expires_at > NOW()
        """, {"d": digits})
        return [int(r[0]) for r in cur.fetchall()]


def _schedule(game) -> str:
    if game["date"] and game["time"]:
        return (f"{game['lottery'] or 'Lotería sin nombre'}, "
                f"{game['date']}, {game['time']}")
    return "Sin programación" if game["closed"] else "Por programar"


def _together(winning: str) -> str:
    """En Gold, cada «2.º 40» queda en la misma línea."""
    return winning.replace(".º ", ".º ")


def _date_cell(value: str) -> Paragraph:
    """Fecha arriba y hora abajo."""
    date, _, time = value.partition(" ")
    return Paragraph(f"{_escape(date)}<br/><font color='#6B7280' size='8'>"
                     f"{_escape(time)}</font>", _TEXT)


def _overview_story(details) -> list:
    """Primera página cuando hay varios juegos: todos de un vistazo."""
    rows, fills = [], {}
    for i, d in enumerate(details):
        game = d["game"]
        rows.append([
            _p(f"#{game['id']}", _STRONG), _p(game_mode(game)),
            _p(game["status"]), thousands(len(d["players"])),
            _p(d["current"]), _p(_together(d["winning"]) or "-"),
            _p(winners_text(d) or "Pendiente"),
        ])
    closed = sum(1 for d in details if d["game"]["closed"])
    return [
        _banner("Resumen general", "CM APP · Reporte de juegos"),
        Spacer(1, 12),
        _cards([(str(len(details)), "Juegos en este reporte"),
                (str(len(details) - closed), "Activos"),
                (str(closed), "Cerrados"),
                (thousands(sum(d["game"]["reserved"] for d in details)),
                 "Números reservados")]),
        *_section("Todos los juegos",
                  "El detalle de cada juego está en las páginas siguientes."),
        _table(["Juego", "Modalidad", "Estado", "Jugad.", "Vuelta", "Ganador",
                "Quién ganó"],
               rows, [38, 58, 60, 46, 124, 48, _WIDTH - 374], fills),
        PageBreak(),
    ]


def _brief_story(details) -> list:
    """Reporte resumido de varios juegos: seguimiento sin el detalle."""
    rows = []
    for d in details:
        game = d["game"]
        rows.append([
            Paragraph(f"<b>#{game['id']}</b><br/>"
                      f"<font size='8'>{game_mode(game)}</font>", _TEXT),
            Paragraph(f"{_escape(game['status'])}<br/><font color='#6B7280' size='7.5'>"
                      f"{_escape(_schedule(game))}</font>"
                      + (f"<br/><font size='8'>Premios: {game['prize_text']}</font>"
                         if game.get("prize_text") else ""), _TEXT),
            Paragraph(f"{thousands(len(d['players']))} jugad.<br/>"
                      f"<font color='#6B7280' size='7.5'>"
                      f"{thousands(game['reserved'])} números</font>", _TEXT),
            _p(d["current"]),
            _p(_together(d["winning"]) or "-", _STRONG),
            _p(winners_text(d) or "Pendiente"),
        ])
    closed = [d for d in details if d["game"]["closed"]]
    story = [
        _banner("Resumen de juegos", "CM APP · Reporte resumido · "
                + now_text()
                + " (hora de Colombia)"),
        Spacer(1, 12),
        _cards([(str(len(details)), "Juegos en este reporte"),
                (str(len(details) - len(closed)), "Activos"),
                (str(len(closed)), "Cerrados"),
                (thousands(sum(d["game"]["reserved"] for d in details)),
                 "Números reservados")]),
        *_section("Juegos",
                  "Para ver jugadores y números de un juego, descarga ese juego "
                  "o el reporte completo."),
        _table(["Juego", "Estado y sorteo", "Participación", "Vuelta", "Ganador",
                "Quién ganó"],
               rows, [44, 96, 72, 116, 54, _WIDTH - 382]),
    ]
    if not closed:
        return story

    winner_rows, fills = [], {}
    for d in closed:
        game = d["game"]
        label = f"#{game['id']} · {game_mode(game)}"
        for player in d["winners"] or [None]:
            if player:
                fills[len(winner_rows)] = _GREEN
            winner_rows.append([
                _p(label, _STRONG), _p(_together(d["winning"]), _STRONG),
                _player_cell(player) if player
                else _p("Nadie tenía un número ganador"),
            ])
    story += [*_section("Ganadores de los juegos cerrados"),
              _table(["Juego", "Número ganador", "Ganador"], winner_rows,
                     [110, 90, _WIDTH - 200], fills)]
    return story


def _summary_story(conn, detail) -> list:
    game, stats = detail["game"], detail["stats"]
    digits, capacity = game["digits"], stats["capacity"]
    incomplete = sum(1 for p in detail["players"] if len(p["numbers"]) != 5)

    cards = [(thousands(len(detail["players"])), "Jugadores"),
             (thousands(game["reserved"]), "Números reservados"),
             (str(stats["rounds_done"]), "Vueltas completas"),
             (thousands(stats["repeated"]), "Números repetidos")]
    if game["closed"]:
        numbers = game.get("winning_numbers") or []
        if len(numbers) > 1:
            # En la tarjeta van solo los números, en orden de premio
            cards.append((" · ".join(fmt_number(n, digits) for n in numbers),
                          "Ganadores, en orden"))
        else:
            cards.append((detail["winning"], winning_title(game)))

    rows = [["Sorteo", _schedule(game)],
            ["Vuelta al cerrar" if game["closed"] else "Vuelta actual",
             detail["current"]],
            ["Números que tiene el juego", thousands(capacity)],
            ["Máximo de veces que está un mismo número", str(stats["max_times"])],
            ["Primera reserva", game["first_reserved_at"]],
            ["Última reserva", game["last_reserved_at"]]]
    if game["closed"]:
        rows.append([winning_title(game), detail["winning"]])
        rows.append(["Cantidad de ganadores", str(len(detail["winners"]))])
    rows += [list(item) for item in game.get("extra", [])]
    if stats["ahead"]:
        # Pasa si alguien cambia sus números justo al completarse una vuelta, o
        # si el administrador borra una selección: lo liberado sale primero
        rows.append(["Adelantados porque se liberaron otros", str(stats["ahead"])])
    if incomplete:
        rows.append(["Jugadores sin 5 números exactos", str(incomplete)])
    if stats["out_of_range"]:
        rows.append([f"Números fuera del rango {fmt_number(0, digits)} a "
                     f"{fmt_number(capacity - 1, digits)}",
                     str(stats["out_of_range"])])
    # Los apartados son del juego que está recibiendo reservas
    if game["open"]:
        rows.append(["Apartados sin confirmar al consultar",
                     str(len(_held_numbers(conn, digits)))])

    return [Spacer(1, 12), _cards(cards), *_section("Resumen del juego"),
            _table(["Dato", "Resultado"],
                   [[_p(a), _p(b, _STRONG)] for a, b in rows],
                   [230, _WIDTH - 230])]


def _rounds_story(detail) -> list:
    closed = detail["game"]["closed"]
    capacity = thousands(detail["stats"]["capacity"])
    rows = [[f"Vuelta {r['round']}", f"{thousands(r['given'])} de {capacity}",
             thousands(r["missing"]), r["status"]] for r in detail["rounds"]]
    fills = {i: _GREEN for i, r in enumerate(detail["rounds"])
             if r["status"] == "Completa"}
    return [*_section("Vuelta por vuelta",
                      "Un número solo se repite cuando ya salieron todos. En verde: "
                      "vueltas completas."),
            _table(["Vuelta", "Números que salieron",
                    "Faltaron" if closed else "Faltan", "Estado"],
                   rows, [90, 180, 90, _WIDTH - 360], fills)]


def _numbers_cell(player, detail) -> Paragraph:
    """Los números del jugador, marcando repetidos y el ganador."""
    uses = detail["stats"]["uses"]
    parts = []
    for n in player["numbers"]:
        text = fmt_number(n, detail["game"]["digits"])
        if uses.get(n, 0) > 1:
            text += f"<font size='7' color='#B45309'>&nbsp;x{uses[n]}</font>"
        if is_winning(detail["game"], n):
            text = f"<font color='#15803D'><u>{text}</u></font>"
        parts.append(text)
    return Paragraph(" &nbsp;&nbsp; ".join(parts), _NUMBERS)


def _player_cell(player) -> Paragraph:
    contact = " · ".join(x for x in (player["phone"], player["code"]) if x)
    detail = " · ".join(x for x in (contact, player["plan"]) if x)
    award = ("<br/><font color='#14532D' size='8'>"
             f"<b>{_escape(player['award'])}</b></font>"
             if player.get("award") else "")
    return Paragraph(
        f"<b>{_escape(player['name'])}</b><br/>"
        f"<font color='#6B7280' size='7.5'>{_escape(detail)}</font>{award}", _TEXT)


def _winners_story(detail) -> list:
    story = _section(f"Ganadores · {winning_title(detail['game']).lower()} "
                     f"{detail['winning']}")
    if not detail["winners"]:
        story.append(_p("Ningún jugador tenía un número ganador.", _STRONG))
        return story
    rows = [[_player_cell(p), _numbers_cell(p, detail), _date_cell(p["reserved_at"])]
            for p in detail["winners"]]
    story.append(_table(["Ganador", "Sus números", "Reservó"], rows,
                        [215, _WIDTH - 295, 80],
                        {i: _GREEN for i in range(len(rows))}))
    return story


def _players_story(detail) -> list:
    rows, fills = [], {}
    for i, p in enumerate(detail["players"]):
        if p["won"]:
            fills[i] = _GREEN
        rows.append([str(i + 1), _player_cell(p), _numbers_cell(p, detail),
                     _date_cell(p["reserved_at"])])
    return [
        *_section(f"Jugadores y sus números ({len(detail['players'])})",
                  "En orden de reserva. x2, x3...: ese número lo tienen 2, 3 o más "
                  "jugadores. En verde: ganador."),
        _table(["#", "Jugador", "Sus números", "Reservó"], rows,
               [28, 190, _WIDTH - 298, 80], fills),
    ]


def _rejected_story(detail) -> list:
    """Reservas rechazadas por falta de pago (solo Gold)."""
    if not detail.get("rejected"):
        return []
    rows = [[_player_cell(p),
             _p("  ".join(fmt_number(n, detail["game"]["digits"]) for n in p["numbers"])),
             _date_cell(p["reserved_at"])] for p in detail["rejected"]]
    return [*_section(f"Reservas rechazadas ({len(rows)})",
                      "No se confirmó el pago: estos números quedaron libres."),
            _table(["Jugador", "Números que había escogido", "Reservó"], rows,
                   [215, _WIDTH - 295, 80])]


def _holders_story(detail) -> list:
    """Quién tiene cada número; los repetidos van resaltados."""
    game = detail["game"]
    rows, fills = [], {}
    for i, (number, holders) in enumerate(detail["holders"]):
        won = is_winning(game, number)
        names = "<br/>".join(
            f"<font color='#6B7280'>{turn}.ª</font>&nbsp; {_escape(holder_label(p))}"
            for turn, p in enumerate(holders, 1))
        if won:
            names += "<br/><b>NÚMERO GANADOR</b>"
        if won or len(holders) > 1:
            fills[i] = _GREEN if won else _ORANGE
        rows.append([Paragraph(fmt_number(number, game["digits"]), _NUMBERS),
                     str(len(holders)), Paragraph(names, _TEXT)])
    return [
        *_section(f"Quién tiene cada número ({thousands(len(detail['holders']))})",
                  "En naranja: números repetidos. En verde: el ganador. 1.ª es quien "
                  "lo recibió primero, 2.ª quien lo recibió al repetirse, y así "
                  "sucesivamente."),
        _table(["Número", "Veces", "Quién lo tiene"], rows,
               [70, 45, _WIDTH - 115], fills),
    ]


def _pending_story(detail) -> list:
    """Lo que falta (o faltó al cerrar) en la vuelta en curso."""
    game, stats = detail["game"], detail["stats"]
    digits, pending = game["digits"], stats["pending"]
    title = pending_title(stats, game["closed"])

    if len(pending) > MAX_PENDING_LISTED:
        return [*_section(title), _p(
            "Son demasiados para listarlos. Aparecen aquí cuando falten "
            f"{thousands(MAX_PENDING_LISTED)} o menos.")]

    base = [("FONTNAME", (0, 0), (-1, -1), "Helvetica"),
            ("TEXTCOLOR", (0, 0), (-1, -1), _INK),
            ("ALIGN", (0, 0), (-1, -1), "CENTER"),
            ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
            ("GRID", (0, 0), (-1, -1), 1.5, colors.white),
            ("LEFTPADDING", (0, 0), (-1, -1), 1),
            ("RIGHTPADDING", (0, 0), (-1, -1), 1),
            ("BOTTOMPADDING", (0, 0), (-1, -1), 5)]

    if digits <= _MAX_GRID_DIGITS:
        # Cuadro completo: en verde lo pendiente, en gris lo que ya salió
        def text(n: int) -> str:
            times = stats["uses"].get(n, 0)
            return fmt_number(n, digits) + (f" x{times}" if times > 1 else "")

        grid = [[text(r * 10 + c) for c in range(10)]
                for r in range(stats["capacity"] // 10)]
        marks = base + [("FONTSIZE", (0, 0), (-1, -1), 8.5),
                        ("BACKGROUND", (0, 0), (-1, -1), _ZEBRA),
                        ("TEXTCOLOR", (0, 0), (-1, -1), _MUTED)]
        for n in pending:
            cell = (n % 10, n // 10)
            marks += [("BACKGROUND", cell, cell, _GREEN),
                      ("TEXTCOLOR", cell, cell, _INK),
                      ("FONTNAME", cell, cell, "Helvetica-Bold")]
        note = ("En verde: pendientes en esta vuelta. En gris: ya salieron. "
                "x2, x3...: veces que está reservado.")
    else:
        grid = [[fmt_number(n, digits) for n in pending[i:i + 10]]
                for i in range(0, len(pending), 10)]
        grid[-1] += [""] * (10 - len(grid[-1]))
        marks = base + [("FONTSIZE", (0, 0), (-1, -1), 9),
                        ("BACKGROUND", (0, 0), (-1, -1), _ZEBRA)]
        note = ""

    table = LongTable(grid, colWidths=[_WIDTH / 10] * 10)
    table.setStyle(TableStyle(marks))
    story = [*_section(title, note), table]
    # Un cuadro corto no se parte entre dos páginas
    return [KeepTogether(story)] if len(grid) <= 20 else story


def _game_story(conn, detail: Dict[str, Any], now: str) -> list:
    game = detail["game"]
    subtitle = f"{game['status']} · Consulta del {now} (hora de Colombia)"
    if not game["closed"]:
        subtitle += " · Los datos cambian con nuevas reservas"
    title = f"{game_name(game)} #{game['id']}"
    if game_name(game) != game_mode(game):
        title += f" · {game_mode(game)}"
    story = [_banner(title, subtitle)]
    story += _summary_story(conn, detail)
    story += _rounds_story(detail)
    if game["closed"]:
        story += _winners_story(detail)
    story += _players_story(detail)
    story += _rejected_story(detail)
    story += _holders_story(detail)
    story += _pending_story(detail)
    return story


def _page_footer(canvas, doc) -> None:
    canvas.saveState()
    canvas.setStrokeColor(_LINE)
    canvas.line(_MARGIN, 34, letter[0] - _MARGIN, 34)
    canvas.setFillColor(_MUTED)
    canvas.setFont("Helvetica", 7.5)
    canvas.drawString(_MARGIN, 22, "CM APP · Reporte de juegos")
    canvas.drawRightString(letter[0] - _MARGIN, 22, f"Página {doc.page}")
    canvas.restoreState()


def build_games_report(
    conn, games: List[Dict[str, Any]], full: bool = True, load=game_detail
) -> bytes:
    """
    full: el detalle de cada juego, cada uno en página nueva.
    Sin full: solo la tabla de juegos y los ganadores.
    """
    now = now_text()
    out = BytesIO()
    title = (f"Juego #{games[0]['id']}" if len(games) == 1
             else "Reporte de juegos")
    doc = SimpleDocTemplate(out, pagesize=letter, title=title, author="CM APP",
                            leftMargin=_MARGIN, rightMargin=_MARGIN,
                            topMargin=_MARGIN, bottomMargin=48)

    details = [load(conn, game) for game in games]
    if full:
        story: list = _overview_story(details) if len(details) > 1 else []
        for index, detail in enumerate(details):
            if index:
                story.append(PageBreak())
            story += _game_story(conn, detail, now)
    else:
        story = _brief_story(details)

    doc.build(story, onFirstPage=_page_footer, onLaterPages=_page_footer)
    return out.getvalue()
