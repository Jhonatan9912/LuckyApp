# app/services/games/rounds.py
"""
Reparto de números por vueltas.

Un juego no se cierra al agotar sus números (100, 1.000, ...): empieza otra
vuelta en el MISMO juego. Ningún número vuelve a entregarse hasta que todos
hayan salido las mismas veces.

`uses` es {número: veces reservado en el juego}; los que no aparecen están en 0.
Son funciones puras: no tocan la base de datos.
"""
import random
from typing import Collection, Dict, List, Mapping

_rng = random.SystemRandom()


def _by_level(capacity: int, uses: Mapping[int, int]) -> Dict[int, List[int]]:
    """{veces usado: [números]}, solo con números dentro del rango."""
    levels: Dict[int, List[int]] = {}
    for n in range(capacity):
        levels.setdefault(uses.get(n, 0), []).append(n)
    return levels


def lowest_levels(capacity: int, uses: Mapping[int, int], k: int) -> List[int]:
    """Las veces usadas de los k números que corresponde entregar ahora."""
    levels = _by_level(capacity, uses)
    result: List[int] = []
    for level in sorted(levels):
        result += [level] * min(k - len(result), len(levels[level]))
        if len(result) == k:
            break
    return result


def pick_numbers(
    capacity: int,
    uses: Mapping[int, int],
    held: Collection[int] = (),
    own: Collection[int] = (),
    k: int = 5,
    rng: random.Random = _rng,
) -> List[int]:
    """
    Elige k números distintos al azar, agotando primero la vuelta en curso.

    held: apartados por otros jugadores. Si la vuelta solo se puede completar
          con ellos, devuelve [] en vez de adelantar la vuelta siguiente.
    own:  los que el jugador ya tiene y quiere cambiar; solo se le repiten
          cuando no queda otro pendiente.
    """
    levels = _by_level(capacity, uses)
    held, own = set(held), set(own)
    chosen: List[int] = []
    for level in sorted(levels):
        take = min(k - len(chosen), len(levels[level]))
        free = [n for n in levels[level] if n not in held]
        if len(free) < take:
            return []
        fresh = [n for n in free if n not in own]
        if len(fresh) >= take:
            chosen += rng.sample(fresh, take)
        else:
            repeat = [n for n in free if n in own]
            chosen += fresh + rng.sample(repeat, take - len(fresh))
        if len(chosen) == k:
            rng.shuffle(chosen)
            return chosen
    return []


def numbers_out_of_turn(
    capacity: int, uses: Mapping[int, int], numbers: Collection[int]
) -> List[int]:
    """
    Números de la selección que todavía no se pueden entregar porque la vuelta
    en curso no se ha completado. Lista vacía = selección válida.
    """
    if not numbers:
        return []
    expected = lowest_levels(capacity, uses, len(numbers))
    if sorted(uses.get(n, 0) for n in numbers) == expected:
        return []
    return [n for n in numbers if uses.get(n, 0) > expected[0]]
