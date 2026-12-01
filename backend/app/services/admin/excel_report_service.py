# app/services/admin/excel_report_service.py
"""
Reporte Excel de juegos:
  - "Resumen": una fila por juego, con enlace a su hoja.
  - "Vueltas": vuelta por vuelta de cada juego.
  - "Ganadores": ganadores de los juegos cerrados, con sus datos.
  - "Jugadores": todos los jugadores de todos los juegos, para filtrar y buscar.
  - "Por número": quién tiene cada número, una fila por vez que salió.
  - Solo en el reporte completo: una hoja por juego con todo lo anterior y los
    números pendientes.
"""
from datetime import datetime
from io import BytesIO
from typing import Any, Dict, List

import openpyxl
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

from app.services.admin.report_data import (
    COLOMBIA, MAX_PENDING_LISTED, fmt_number, game_detail, holder_label,
    game_mode, is_winning, now_text, pending_title, thousands, winners_text,
    winning_title, game_name,
)

_NAVY, _GOLD = "14213D", "D4AF37"
_HEADER_FILL = PatternFill("solid", fgColor=_NAVY)
_ZEBRA_FILL = PatternFill("solid", fgColor="F6F7F9")
_LABEL_FILL = PatternFill("solid", fgColor="EEF0F4")
_WINNER_FILL = PatternFill("solid", fgColor="D3F0D6")
_REPEAT_FILL = PatternFill("solid", fgColor="FDEBD0")

_TEXT = Font(name="Calibri", size=10.5, color="1F2937")
_BOLD = Font(name="Calibri", size=10.5, color="1F2937", bold=True)
_HEADER_FONT = Font(name="Calibri", size=10.5, color="FFFFFF", bold=True)
_BANNER_FONT = Font(name="Calibri", size=17, color=_GOLD, bold=True)
_NOTE_FONT = Font(name="Calibri", size=10, color="6B7280", italic=True)
_SECTION_FONT = Font(name="Calibri", size=13, color=_NAVY, bold=True)
_LINK = Font(name="Calibri", size=10.5, color="1D4ED8", bold=True, underline="single")

_LINE = Side(style="thin", color="DDE1E7")
_BORDER = Border(left=_LINE, right=_LINE, top=_LINE, bottom=_LINE)
_SECTION_BORDER = Border(bottom=Side(style="medium", color=_GOLD))
_LEFT = Alignment(horizontal="left", vertical="center")
_CENTER = Alignment(horizontal="center", vertical="center")
_WRAP = Alignment(horizontal="left", vertical="center", wrap_text=True)
_HEADER_ALIGN = Alignment(horizontal="center", vertical="center", wrap_text=True)

_NUMBER_HEADERS = [f"Número {i}" for i in range(1, 6)]
# Hoja de cada juego: "#", jugador, teléfono, código, plan, 5 números, ...
_GAME_WIDTHS = [11, 32, 15, 14, 32, 11, 11, 11, 11, 11, 24, 48, 12]
_LAST_COLUMN = len(_GAME_WIDTHS)
# Combinar celdas es muy lento en openpyxl cuando son miles de filas
_MAX_MERGED_ROWS = 2000


def _put(ws, row: int, column: int, value, fill=None, font=_TEXT, align=None):
    cell = ws.cell(row=row, column=column, value=value)
    if isinstance(value, str):
        cell.data_type = "s"  # un nombre que empiece por "=" no es una fórmula
    # Textos a la izquierda; cantidades y códigos (sin espacios) al centro
    centered = not isinstance(value, str) or (len(value) <= 12 and " " not in value)
    cell.alignment = align or (_CENTER if centered else _LEFT)
    cell.font = font
    cell.border = _BORDER
    if fill:
        cell.fill = fill
    return cell


def _write_row(ws, row: int, values: list, fill=None, font=_TEXT) -> None:
    """Fila de tabla; sin color propio, se alterna blanco y gris."""
    if fill is None and row % 2:
        fill = _ZEBRA_FILL
    for column, value in enumerate(values, 1):
        _put(ws, row, column, value, fill, font)
    ws.row_dimensions[row].height = 18


def _header(ws, row: int, values: list) -> None:
    for column, value in enumerate(values, 1):
        _put(ws, row, column, value, _HEADER_FILL, _HEADER_FONT, _HEADER_ALIGN)
    ws.row_dimensions[row].height = 30


def _banner(ws, title: str, note: str, columns: int) -> None:
    for row, text, font, height in ((1, title, _BANNER_FONT, 34),
                                    (2, note, _NOTE_FONT, 20)):
        cell = ws.cell(row=row, column=1, value=text)
        cell.data_type = "s"
        cell.font, cell.alignment = font, _LEFT
        ws.row_dimensions[row].height = height
    for column in range(1, columns + 1):
        ws.cell(row=1, column=column).fill = _HEADER_FILL


def _widths(ws, widths: list) -> None:
    for i, width in enumerate(widths, 1):
        ws.column_dimensions[get_column_letter(i)].width = width


def _setup(ws, widths: list, tab: str, repeat_row: int = None) -> None:
    """Aspecto y ajustes de impresión comunes a todas las hojas."""
    _widths(ws, widths)
    ws.sheet_view.showGridLines = False
    ws.sheet_properties.tabColor = tab
    ws.sheet_properties.pageSetUpPr.fitToPage = True
    ws.page_setup.orientation = "landscape"
    ws.page_setup.paperSize = ws.PAPERSIZE_LETTER
    ws.page_setup.fitToWidth = 1
    ws.page_setup.fitToHeight = 0
    ws.page_margins.left = ws.page_margins.right = 0.3
    ws.page_margins.top = ws.page_margins.bottom = 0.5
    ws.print_options.horizontalCentered = True
    ws.oddFooter.left.text = "CM APP · Reporte de juegos"
    ws.oddFooter.right.text = "Página &P de &N"
    if repeat_row:
        ws.print_title_rows = f"{repeat_row}:{repeat_row}"


class _ListSheet:
    """Hoja de una sola tabla con filtros, que crece juego por juego."""

    _HEADER_ROW = 4

    def __init__(self, wb, name, title, note, headers, widths, empty):
        self.ws = wb.create_sheet(name)
        self.title, self.note, self.empty = title, note, empty
        self.headers, self.widths = headers, widths
        self.row = self._HEADER_ROW
        _header(self.ws, self.row, headers)

    def add(self, values: list, fill=None) -> None:
        self.row += 1
        _write_row(self.ws, self.row, values, fill=fill)

    def finish(self) -> None:
        ws = self.ws
        _banner(ws, self.title, self.note, len(self.headers))
        ws.auto_filter.ref = (f"A{self._HEADER_ROW}:"
                              f"{get_column_letter(len(self.headers))}{self.row}")
        ws.freeze_panes = f"A{self._HEADER_ROW + 1}"
        if self.row == self._HEADER_ROW:
            ws.cell(row=self.row + 1, column=1, value=self.empty).font = _NOTE_FONT
        _setup(ws, self.widths, _GOLD, self._HEADER_ROW)


def _numbers_cells(player, digits: int) -> list:
    cells = [fmt_number(n, digits) for n in player["numbers"][:5]]
    return cells + [""] * (5 - len(cells))


def _repeated_of(player, detail) -> str:
    """Cuáles de sus números también los tienen otros."""
    uses = detail["stats"]["uses"]
    return ", ".join(
        f"{fmt_number(n, detail['game']['digits'])} (x{uses[n]})"
        for n in player["numbers"] if uses.get(n, 0) > 1) or "Ninguno"


def _result(game, player) -> str:
    if not game["closed"]:
        return "En juego"
    return "GANÓ" if player["won"] else "No ganó"


def _paint_numbers(ws, row: int, first_column: int, player, detail) -> None:
    for offset, number in enumerate(player["numbers"][:5]):
        cell = ws.cell(row=row, column=first_column + offset)
        cell.font = _BOLD
        if is_winning(detail["game"], number):
            cell.fill = _WINNER_FILL
        elif detail["stats"]["uses"].get(number, 0) > 1:
            cell.fill = _REPEAT_FILL


def _section(ws, row: int, title: str) -> int:
    """Título de sección subrayado en dorado; devuelve la fila siguiente."""
    ws.cell(row=row, column=1, value=title).font = _SECTION_FONT
    for column in range(1, _LAST_COLUMN + 1):
        ws.cell(row=row, column=column).border = _SECTION_BORDER
    ws.row_dimensions[row].height = 24
    return row + 1


def _span(ws, row: int, first: int, last: int, value, fill=None, font=_TEXT,
          align=_WRAP, merge: bool = True) -> None:
    """Un valor que ocupa varias columnas."""
    for column in range(first + 1, last + 1):
        cell = ws.cell(row=row, column=column)
        cell.border = _BORDER
        if fill:
            cell.fill = fill
    _put(ws, row, first, value, fill, font, align if merge else _LEFT)
    if merge:
        ws.merge_cells(start_row=row, start_column=first,
                       end_row=row, end_column=last)


def _fit_height(ws, row: int, text: str, chars_per_line: int) -> None:
    """Excel no ajusta solo el alto de las celdas combinadas."""
    lines = 1 + len(text) // chars_per_line
    ws.row_dimensions[row].height = max(18, 15 * lines)


def _game_info(ws, detail) -> int:
    game, stats = detail["game"], detail["stats"]
    info = [
        ("Lotería", game["lottery"] or "Sin programar"),
        ("Sorteo", f"{game['date']} {game['time']}".strip() or "Sin programar"),
        ("Primera reserva", game["first_reserved_at"]),
        ("Última reserva", game["last_reserved_at"]),
        ("Jugadores", len(detail["players"])),
        ("Números reservados", game["reserved"]),
        ("Vueltas completas", stats["rounds_done"]),
        ("Vuelta al cerrar" if game["closed"] else "Vuelta actual", detail["current"]),
        ("Números repetidos", stats["repeated"]),
        ("Máximo de veces de un número", stats["max_times"]),
        (winning_title(game), detail["winning"] or "Pendiente"),
        ("Ganadores", winners_text(detail) or "Pendiente"),
        *game.get("extra", []),
    ]
    row = 3
    for label, value in info:
        row += 1
        _span(ws, row, 1, 2, label, _LABEL_FILL, _BOLD)
        highlight = _WINNER_FILL if label == "Ganadores" and game["closed"] else None
        _span(ws, row, 3, 9, value, highlight, _BOLD)
        _fit_height(ws, row, str(value), 100)
    return row


def _game_sheet(ws, detail) -> None:
    game, stats = detail["game"], detail["stats"]
    digits = game["digits"]
    _banner(ws, f"Gold #{game['id']} · {game['status']}"
            if game_name(game) == game_mode(game) else
            f"{game_name(game)} #{game['id']} · {game_mode(game)} · {game['status']}",
            "Naranja: número repetido. Verde: ganador.", _LAST_COLUMN)
    row = _game_info(ws, detail)

    row = _section(ws, row + 2, "Vuelta por vuelta")
    _header(ws, row, ["Vuelta", "Números que salieron",
                      "Faltaron" if game["closed"] else "Faltan"])
    _span(ws, row, 4, 5, "Estado", _HEADER_FILL, _HEADER_FONT, _HEADER_ALIGN)
    for r in detail["rounds"]:
        row += 1
        fill = _WINNER_FILL if r["status"] == "Completa" else None
        _write_row(ws, row, [r["round"], r["given"], r["missing"]], fill=fill)
        _span(ws, row, 4, 5, r["status"], fill, align=_CENTER)

    row = _section(ws, row + 2, f"Jugadores y sus números ({len(detail['players'])})")
    headers = ["#", "Jugador", "Teléfono", "Código", game.get("plan_header", "Plan actual"),
               *_NUMBER_HEADERS, "Reservó", "Repetidos que tiene", "Resultado"]
    _header(ws, row, headers)
    header_row = row
    for index, p in enumerate(detail["players"], 1):
        row += 1
        _write_row(ws, row, [index, p["name"], p["phone"], p["code"], p["plan"],
                             *_numbers_cells(p, digits), p["reserved_at"],
                             _repeated_of(p, detail), _result(game, p)],
                   fill=_WINNER_FILL if p["won"] else None,
                   font=_BOLD if p["won"] else _TEXT)
        ws.cell(row=row, column=12).alignment = _WRAP
        _fit_height(ws, row, _repeated_of(p, detail), 56)
        _paint_numbers(ws, row, 6, p, detail)
    ws.auto_filter.ref = f"A{header_row}:{get_column_letter(len(headers))}{row}"

    if detail.get("rejected"):
        row = _section(ws, row + 2, f"Reservas rechazadas ({len(detail['rejected'])})")
        _header(ws, row, ["#", "Jugador", "Teléfono", "Código", "Pago",
                          *_NUMBER_HEADERS, "Reservó"])
        for index, p in enumerate(detail["rejected"], 1):
            row += 1
            _write_row(ws, row, [index, p["name"], p["phone"], p["code"], p["plan"],
                                 *_numbers_cells(p, digits), p["reserved_at"]])

    merge = len(detail["holders"]) <= _MAX_MERGED_ROWS
    row = _section(ws, row + 2, "Quién tiene cada número (en orden de reserva)")
    _header(ws, row, ["Número", "Veces"])
    _span(ws, row, 3, _LAST_COLUMN, "Quién lo tiene", _HEADER_FILL, _HEADER_FONT,
          _HEADER_ALIGN)
    for number, holders in detail["holders"]:
        row += 1
        fill = (_WINNER_FILL if is_winning(game, number)
                else _REPEAT_FILL if len(holders) > 1
                else _ZEBRA_FILL if row % 2 else None)
        _put(ws, row, 1, fmt_number(number, digits), fill, _BOLD, _CENTER)
        _put(ws, row, 2, len(holders), fill, align=_CENTER)
        names = "     ".join(f"{turn}.ª: {holder_label(p)}"
                             for turn, p in enumerate(holders, 1))
        _span(ws, row, 3, _LAST_COLUMN, names, fill, merge=merge)
        if merge:
            _fit_height(ws, row, names, 170)

    pending = stats["pending"]
    row = _section(ws, row + 2, pending_title(stats, game["closed"]))
    if len(pending) > MAX_PENDING_LISTED:
        ws.cell(row=row, column=1, value=(
            "Son demasiados para listarlos. Aparecen aquí cuando falten "
            f"{thousands(MAX_PENDING_LISTED)} o menos.")).font = _NOTE_FONT
    else:
        # De a 5 por fila, bajo las columnas de los números de los jugadores
        for start in range(0, len(pending), 5):
            for offset, number in enumerate(pending[start:start + 5]):
                _put(ws, row, 6 + offset, fmt_number(number, digits),
                     _LABEL_FILL, _BOLD, _CENTER)
            row += 1

    ws.freeze_panes = "A3"
    _setup(ws, _GAME_WIDTHS, _NAVY)


def build_excel_report(
    conn, games: List[Dict[str, Any]], title: str, full: bool = True,
    load=game_detail,
) -> bytes:
    wb = openpyxl.Workbook()
    # "Pago" en Gold; en los demás juegos, el plan del jugador
    headers = {g.get("plan_header", "Plan actual") for g in games}
    plan_header = ("Plan o pago" if len(headers) > 1
                   else next(iter(headers), "Plan actual"))
    summary = wb.active
    summary.title = "Resumen"

    rounds = _ListSheet(
        wb, "Vueltas", "Vuelta por vuelta",
        "Un número solo se repite cuando ya salieron todos los del juego.",
        ["Juego", "Modalidad", "Estado", "Vuelta", "Números que salieron",
         "De un total de", "Faltan", "Estado de la vuelta"],
        [10, 14, 24, 10, 22, 16, 12, 24], "No hay vueltas que mostrar.")
    gold = any("prize_text" in g for g in games)
    winners = _ListSheet(
        wb, "Ganadores", "Ganadores",
        "Solo juegos cerrados.",
        ["Juego", "Modalidad", "Lotería", "Fecha sorteo", "Número ganador",
         "Jugador", "Teléfono", "Código", plan_header, *_NUMBER_HEADERS,
         "Reservó", *(["Premios que ganó"] if gold else [])],
        [10, 14, 22, 14, 22 if gold else 14, 32, 15, 14, 28, 11, 11, 11, 11, 11, 22,
         *([60] if gold else [])],
        "No hay juegos cerrados en esta selección.")
    everyone = _ListSheet(
        wb, "Jugadores", "Todos los jugadores",
        "Naranja: número repetido. Verde: ganador. Filtra con las flechas del "
        "encabezado.",
        ["Juego", "Modalidad", "Estado", "Lotería", "Fecha sorteo", "Jugador",
         "Teléfono", "Código", plan_header, *_NUMBER_HEADERS, "Reservó",
         "Repetidos que tiene", "Número ganador", "Resultado"],
        [10, 14, 24, 22, 14, 32, 15, 14, 32, 11, 11, 11, 11, 11, 24, 50, 17, 12],
        "No hay jugadores que mostrar.")
    by_number = _ListSheet(
        wb, "Por número", "Quién tiene cada número",
        "Una fila por cada vez que salió. \"Vez\" 1 es quien lo recibió primero.",
        ["Juego", "Modalidad", "Estado", "Número", "Veces que está", "¿Repetido?",
         "Vez", "Jugador", "Teléfono", "Código", "Reservó", "Resultado"],
        [10, 14, 24, 12, 14, 13, 8, 32, 15, 14, 22, 12],
        "No hay números que mostrar.")

    summary_headers = [
        "Juego", "Modalidad", "Estado", "Lotería", "Fecha sorteo", "Hora",
        "Jugadores", "Números reservados", "Vueltas completas",
        "Vuelta actual o al cerrar", "Faltan en esa vuelta", "Números repetidos",
        "Máx. veces un número", "Número ganador", "Cantidad ganadores",
        "Ganadores", "Primera reserva", "Última reserva",
    ]
    if gold:
        summary_headers.append("Premios")
    generated = f"{now_text()} (Colombia)"
    hint = ("Toca el número de un juego para ver su detalle." if full else
            "Reporte resumido: en las demás hojas puedes filtrar por juego, jugador "
            "o número.")
    _banner(summary, title, f"Generado el {generated}. {hint}", len(summary_headers))
    _header(summary, 4, summary_headers)

    summary_row = 4
    for game in games:
        detail = load(conn, game)
        stats = detail["stats"]
        digits, mode = game["digits"], game_mode(game)
        sheet_name = f"{game_name(game)} {game['id']}"

        summary_row += 1
        _write_row(summary, summary_row, [
            game["id"], mode, game["status"], game["lottery"] or "Sin programar",
            game["date"] or "-", game["time"] or "-",
            len(detail["players"]), game["reserved"],
            stats["rounds_done"], detail["current"], len(stats["pending"]),
            stats["repeated"], stats["max_times"], detail["winning"] or "-",
            len(detail["winners"]) if game["closed"] else "-",
            winners_text(detail) or "Pendiente", game["first_reserved_at"],
            game["last_reserved_at"],
            *([game.get("prize_text", "-")] if gold else []),
        ])
        # textos largos: en varias líneas
        for column in (10, 14, 16, *([19] if gold else [])):
            summary.cell(row=summary_row, column=column).alignment = _WRAP
        summary.row_dimensions[summary_row].height = max(
            48 if gold else 32, 15 * (1 + len(winners_text(detail)) // 40))
        if full:
            link = summary.cell(row=summary_row, column=1)
            link.hyperlink = f"#'{sheet_name}'!A1"
            link.font = _LINK

        for r in detail["rounds"]:
            rounds.add([game["id"], mode, game["status"], r["round"], r["given"],
                        stats["capacity"], r["missing"], r["status"]],
                       fill=_WINNER_FILL if r["status"] == "Completa" else None)

        if game["closed"]:
            common = [game["id"], mode, game["lottery"] or "Sin programar",
                      game["date"] or "-", detail["winning"]]
            for p in detail["winners"]:
                winners.add(common + [p["name"], p["phone"], p["code"], p["plan"],
                                      *_numbers_cells(p, digits), p["reserved_at"],
                                      *([p.get("award", "")] if gold else [])],
                            fill=_WINNER_FILL)
                if gold:
                    for column in (5, len(common) + 11):
                        winners.ws.cell(row=winners.row,
                                        column=column).alignment = _WRAP
                    _fit_height(winners.ws, winners.row, p.get("award", ""), 55)
            if not detail["winners"]:
                winners.add(common + ["Nadie tenía un número ganador"])

        for p in detail["players"]:
            everyone.add([
                game["id"], mode, game["status"], game["lottery"] or "Sin programar",
                game["date"] or "-",
                p["name"], p["phone"], p["code"], p["plan"],
                *_numbers_cells(p, digits), p["reserved_at"],
                _repeated_of(p, detail), detail["winning"], _result(game, p),
            ], fill=_WINNER_FILL if p["won"] else None)
            _paint_numbers(everyone.ws, everyone.row, 10, p, detail)

        for number, holders in detail["holders"]:
            won = is_winning(game, number)
            repeated = len(holders) > 1
            for turn, p in enumerate(holders, 1):
                result = ("GANÓ" if won else "No ganó") if game["closed"] else "En juego"
                by_number.add([
                    game["id"], mode, game["status"], fmt_number(number, digits),
                    len(holders), "Sí" if repeated else "No", turn, p["name"],
                    p["phone"], p["code"], p["reserved_at"], result,
                ], fill=_WINNER_FILL if won else _REPEAT_FILL if repeated else None)

        if full:
            _game_sheet(wb.create_sheet(sheet_name), detail)

    if not games:
        summary["A5"] = "No hay juegos con números reservados en esta selección."

    summary.auto_filter.ref = (f"A4:{get_column_letter(len(summary_headers))}"
                               f"{summary_row}")
    summary.freeze_panes = "B5"
    _setup(summary, [10, 14, 20, 20, 14, 12, 12, 14, 12, 38, 14, 14, 14, 14, 14,
                     44, 22, 22, 24], _NAVY, 4)
    for sheet in (rounds, winners, everyone, by_number):
        sheet.finish()

    out = BytesIO()
    wb.save(out)
    return out.getvalue()
