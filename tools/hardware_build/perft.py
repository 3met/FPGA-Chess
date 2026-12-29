"""Generate simulation inputs for the move and board pipelines."""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from random import Random

import chess

from software.engine.protocol import STARTPOS_FEN, encode_fen, encode_uci_move

from .common import BuildError


@dataclass(frozen=True)
class PerftCase:
    """A reference leaf count at the full regression depth."""

    name: str
    fen: str
    depth: int
    nodes: int


PERFT_POSITIONS: tuple[PerftCase, ...] = (
    PerftCase("startpos", STARTPOS_FEN, 5, 4865609),
    PerftCase("castling", "r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1", 3, 13744),
    PerftCase("en-passant-and-check", "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1", 3, 2812),
    PerftCase("promotions", "4k3/P7/8/8/8/8/7p/4K3 w - - 0 1", 3, 699),
    PerftCase("checkmate", "7k/6Q1/7K/8/8/8/8/8 b - - 0 1", 2, 0),
    PerftCase("wiki position #2", "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq -", 4, 4085603),
    PerftCase("wiki position #3", "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1", 5, 674624),
    PerftCase("wiki position #4", "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1", 5, 15833292),
    PerftCase("wiki position #5", "rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ - 1 8", 4, 2103487),
    PerftCase("wiki position #6", "r4rk1/1pp1qppp/p1np1n2/2b1p1B1/2B1P1b1/P1NP1N2/1PP1QPPP/R4RK1 w - - 0 10", 4, 3894594),
    PerftCase("ep-illegal-white", "8/5bk1/8/2Pp4/8/1K6/8/8 w - d6 0 1", 6, 824064),
    PerftCase("ep-illegal-black", "8/8/1k6/8/2pP4/8/5BK1/8 b - d3 0 1", 6, 824064),
    PerftCase("ep-checks-black", "8/8/1k6/2b5/2pP4/8/5K2/8 b - d3 0 1", 6, 1440467),
    PerftCase("ep-checks-white", "8/5k2/8/2Pp4/2B5/1K6/8/8 w - d6 0 1", 6, 1440467),
    PerftCase("short-castle-check-white", "5k2/8/8/8/8/8/8/4K2R w K - 0 1", 6, 661072),
    PerftCase("short-castle-check-black", "4k2r/8/8/8/8/8/8/5K2 b k - 0 1", 6, 661072),
    PerftCase("long-castle-check-white", "3k4/8/8/8/8/8/8/R3K3 w Q - 0 1", 6, 803711),
    PerftCase("long-castle-check-black", "r3k3/8/8/8/8/8/8/3K4 b q - 0 1", 6, 803711),
    PerftCase("castling-rook-capture-white", "r3k2r/1b4bq/8/8/8/8/7B/R3K2R w KQkq - 0 1", 4, 1274206),
    PerftCase("castling-rook-capture-black", "r3k2r/7b/8/8/8/8/1B4BQ/R3K2R b KQkq - 0 1", 4, 1274206),
    PerftCase("castling-prevented-black", "r3k2r/8/3Q4/8/8/5q2/8/R3K2R b KQkq - 0 1", 4, 1720476),
    PerftCase("castling-prevented-white", "r3k2r/8/5Q2/8/8/3q4/8/R3K2R w KQkq - 0 1", 4, 1720476),
    PerftCase("promote-out-of-check-white", "2K2r2/4P3/8/8/8/8/8/3k4 w - - 0 1", 6, 3821001),
    PerftCase("promote-out-of-check-black", "3K4/8/8/8/8/8/4p3/2k2R2 b - - 0 1", 6, 3821001),
    PerftCase("discovered-check-black", "8/8/1P2K3/8/2n5/1q6/8/5k2 b - - 0 1", 5, 1004658),
    PerftCase("discovered-check-white", "5K2/8/1Q6/2N5/8/1p2k3/8/8 w - - 0 1", 5, 1004658),
    PerftCase("promote-gives-check-white", "4k3/1P6/8/8/8/8/K7/8 w - - 0 1", 6, 217342),
    PerftCase("promote-gives-check-black", "8/k7/8/8/8/8/1p6/4K3 b - - 0 1", 6, 217342),
    PerftCase("underpromote-check-white", "8/P1k5/K7/8/8/8/8/8 w - - 0 1", 6, 92683),
    PerftCase("underpromote-check-black", "8/8/8/8/8/k7/p1K5/8 b - - 0 1", 6, 92683),
    PerftCase("self-stalemate-white", "K1k5/8/P7/8/8/8/8/8 w - - 0 1", 6, 2217),
    PerftCase("self-stalemate-black", "8/8/8/8/8/p7/8/k1K5 b - - 0 1", 6, 2217),
    PerftCase("stalemate-checkmate-white", "8/k1P5/8/1K6/8/8/8/8 w - - 0 1", 7, 567584),
    PerftCase("stalemate-checkmate-black", "8/8/8/8/1k6/8/K1p5/8 b - - 0 1", 7, 567584),
    PerftCase("double-check-black", "8/8/2k5/5q2/5n2/8/5K2/8 b - - 0 1", 4, 23527),
    PerftCase("double-check-white", "8/5k2/8/5N2/5Q2/2K5/8/8 w - - 0 1", 4, 23527),
)

# Short reference trees for move identity, check evasions and special moves.
DIRECTED = (
    PerftCase("depth-zero", STARTPOS_FEN, 0, 1),
    PerftCase("queen-sortie", "rnbqkbnr/1ppppppp/8/p6Q/8/4P3/PPPP1PPP/RNB1KBNR w KQkq - 0 3", 1, 44),
    PerftCase("quiet-evasion", "1k2r3/8/8/8/8/8/R5P1/1NB1K3 w - - 0 1", 2, 89),
    PerftCase("knight-evasion", "2k5/8/5n2/8/8/5n2/1Qp3B1/4K3 w - - 0 1", 2, 84),
    PerftCase("ep-evasion", "k7/8/8/3pP3/4K3/8/pQ6/8 w - d6 0 1", 2, 45),
    PerftCase("blocking-promotion", "K6r/2P5/7k/8/8/8/1Qp5/8 w - - 0 1", 2, 106),
    PerftCase("kings", "4k3/8/8/8/8/8/8/4K3 w - - 0 1", 1, 5),
    PerftCase("short-castle", "k7/8/8/8/8/8/8/4K2R w K - 0 1", 1, 15),
    PerftCase("ep", "k7/8/8/4KPp1/8/8/8/8 w - g6 0 1", 1, 8),
    PerftCase("promotion", "4k3/P7/8/8/8/8/8/4K3 w - - 0 1", 1, 9),
    PerftCase("stalemate", "7k/5K2/6Q1/8/8/8/8/8 b - - 0 1", 1, 0),
    PerftCase("mate", "7k/6Q1/5K2/8/8/8/8/8 b - - 0 1", 1, 0),
    PerftCase("e4", "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq e3 0 1", 1, 20),
)


def random_positions() -> Iterator[PerftCase]:
    """Sample repeatable legal game prefixes at different stages of play."""
    rng = Random(0xC0DE)
    for index in range(64):
        board = chess.Board()
        for _ in range(rng.randrange(1, 121)):
            if board.is_game_over():
                break
            board.push(rng.choice(sorted(board.legal_moves, key=chess.Move.uci)))
        yield PerftCase(f"random-{index}", board.fen(en_passant="fen"), 1, board.legal_moves.count())


def write_vectors(path: Path, full: str | None) -> None:
    """Write root moves and independent leaf counts for the selected depths."""
    cases = DIRECTED + PERFT_POSITIONS
    if full is None:
        cases += tuple(random_positions())
    elif full != "all":
        cases = tuple(case for case in cases if case.name == full)
        if not cases:
            raise BuildError(f"Unknown perft case: {full}")
    with path.open("w", encoding="ascii") as stream:
        print(len(cases), file=stream)
        for case in cases:
            board = chess.Board(case.fen)
            if not board.is_valid():
                raise BuildError(f"Invalid perft position {case.name}: {case.fen}")
            moves = list(board.legal_moves)
            depth, nodes = case.depth, case.nodes
            if full is None and depth > 2:
                depth, nodes = 2, 0
                for move in moves:
                    board.push(move)
                    nodes += board.legal_moves.count()
                    board.pop()
            payload = encode_fen(board.fen(en_passant="fen"))
            print(case.name.replace(" ", "-"), payload[::-1].hex(), int(board.is_check()),
                  depth, nodes, len(moves), file=stream)
            print(*(encode_uci_move(move.uci())[::-1].hex() for move in moves), file=stream)
