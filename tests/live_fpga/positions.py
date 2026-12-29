"""Named positions and expected results for live FPGA checks."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class SearchCase:
    """A named middlegame position for FPGA search and timing checks."""

    name: str
    fen: str


@dataclass(frozen=True)
class FiftyMoveCase:
    """A near-50-move position with a required score and move policy."""

    name: str
    fen: str
    expected_score: str
    required_move: str | None = None
    forbidden_move: str | None = None


@dataclass(frozen=True)
class RepetitionCase:
    """A root move whose line changes from playable to a threefold draw."""

    name: str
    base_fen: str
    moves_to_candidate_root: tuple[str, ...]
    draw_move: str
    should_choose_draw: bool
    draw_replies: tuple[str, ...] = ()

    @property
    def draw_line(self) -> tuple[str, ...]:
        """Return the root move and any opponent reply that completes the draw."""
        return (self.draw_move,) + self.draw_replies

    @property
    def cycle_moves(self) -> tuple[str, ...]:
        """Return one complete cycle from the base position back to itself."""
        return self.moves_to_candidate_root + self.draw_line

    @property
    def final_moves(self) -> tuple[str, ...]:
        """Build history with two prior occurrences of the candidate child position."""
        return self.cycle_moves + self.moves_to_candidate_root

    @property
    def final_child_moves(self) -> tuple[str, ...]:
        """Complete the draw line for the third occurrence of the base position."""
        return self.final_moves + self.draw_line


SANITY_POSITIONS: tuple[SearchCase, ...] = (
    SearchCase("open-game", "r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 3 3"),
    SearchCase("ruy-lopez", "r1bqk2r/1pppbppp/p1n2n2/1B2p3/4P3/5N2/PPPP1PPP/RNBQ1RK1 w kq - 4 6"),
    SearchCase("queen-gambit", "r1bq1rk1/pp1n1ppp/2pbpn2/3p4/3P4/2NBPN2/PPQ1BPPP/R3K2R w KQ - 4 8"),
    SearchCase("sicilian-najdorf", "r2qkb1r/1p1n1ppp/p2pbn2/4p3/4P3/1NN1BP2/PPP3PP/R2QKB1R w KQkq - 1 9"),
    SearchCase("french-winawer", "rnbqk2r/p3nppp/1p2p3/2ppP3/3P4/P1P2N2/2P2PPP/R1BQKB1R w KQkq - 0 8"),
    SearchCase("caro-kann-advance", "r2qkbnr/pp3ppp/2n1p3/3pPb2/3N4/4B3/PPP1BPPP/RN1Q1RK1 b kq - 0 8"),
    SearchCase("kings-indian", "r1bq1rk1/ppp1npbp/3p1np1/3Pp3/2P1P3/2N2N2/PP2BPPP/R1BQ1RK1 w - - 1 9"),
    SearchCase("nimzo-indian", "r1bq1rk1/pp3ppp/2n1pn2/2pp4/1bPP4/2NBPN2/PP3PPP/R1BQ1RK1 w - - 2 8"),
    SearchCase("english", "r1bqk2r/ppp1bppp/1nn5/4p3/8/2N2NP1/PP1PPPBP/R1BQ1RK1 w kq - 6 8"),
    SearchCase("reti", "r1bq1rk1/pp2ppbp/2n2np1/2pp4/4P3/3P1NP1/PPPN1PBP/R1BQ1RK1 w - - 1 8"),
    SearchCase("scotch", "r1b1kb1r/p1ppqppp/2p5/3nP3/2P5/8/PP2QPPP/RNB1KB1R b KQkq - 0 8"),
    SearchCase("italian", "r1bq1rk1/bpp2ppp/p1np1n2/4p3/4P3/1BPP1N2/PP3PPP/RNBQR1K1 w - - 2 9"),
    SearchCase("slav", "r2qk2r/pp1n1ppp/2p1pn2/5b2/PbBP4/2N1PN2/1P3PPP/R1BQ1RK1 w kq - 3 9"),
    SearchCase("dutch", "r1bq1rk1/ppp1p1bp/3p1np1/3Pnp2/2P5/2N2NP1/PP2PPBP/R1BQ1RK1 w - - 1 9"),
    SearchCase("pirc", "r2q1rk1/ppp1ppbp/2np1np1/8/3PPPb1/2NB1N2/PPP3PP/R1BQ1RK1 w - - 7 8"),
    SearchCase("queens-indian", "rn1q1rk1/p1p1bppp/bp2pn2/3p4/2PP4/1P3NP1/P2BPPBP/RN1Q1RK1 w - - 0 9"),
)

# The pawn pair resets the halfmove clock before mating. The losing pair at 96
# falls just short of the draw; the corresponding positions at 97 can draw.
FIFTY_MOVE_CASES: tuple[FiftyMoveCase, ...] = (
    FiftyMoveCase("pawn-before-mate-white", "8/k7/6R1/7R/8/7P/8/3K4 w - - 98 1", "mate 3", required_move="h3h4"),
    FiftyMoveCase("pawn-before-mate-black", "3k4/8/7p/8/7r/6r1/K7/8 b - - 98 1", "mate 3", required_move="h6h5"),
    FiftyMoveCase("knight-defends-draw-white", "8/k7/7R/6R1/8/8/3n4/7K w - - 98 1", "cp 0"),
    FiftyMoveCase("knight-defends-draw-black", "7k/3N4/8/8/6r1/7r/K7/8 b - - 98 1", "cp 0"),
    FiftyMoveCase("mate-before-draw-white-losing", "5q2/3N3k/8/8/6r1/7r/K7/8 w - - 96 1", "mate -3"),
    FiftyMoveCase("mate-before-draw-black-losing", "8/k7/7R/6R1/8/8/3n3K/5Q2 b - - 96 1", "mate -3"),
    FiftyMoveCase("avoid-queen-capture-white", "5q2/3N3k/8/8/6r1/7r/K7/8 w - - 97 1", "cp 0", forbidden_move="d7f8"),
    FiftyMoveCase("avoid-queen-capture-black", "8/k7/7R/6R1/8/8/3n3K/5Q2 b - - 97 1", "cp 0", forbidden_move="d2f1"),
)

# Each base is the position immediately after the complete draw line. Returning to
# the root once primes the TT without a draw; another complete cycle makes the draw
# line repeat it for the third time. Winning cases avoid it, while losing cases take it.
REPETITION_CASES: tuple[RepetitionCase, ...] = (
    # Real-game regressions where the FPGA side repeated an earlier choice
    # after the same root returned with additional game history.
    RepetitionCase(
        "lichess-t9ujrjwq-black-winning",
        "1k6/pbN4p/8/8/BP1q3p/8/P1P5/5QK1 w - - 5 38",
        ("f1f2", "d4a1", "f2f1"),
        "a1d4",
        False,
    ),
    RepetitionCase(
        "lichess-x6xl91ty-white-winning",
        "8/8/7Q/4n3/5k2/8/7K/8 b - - 28 77",
        ("f4f3", "h6h5", "f3f4"),
        "h5h6",
        False,
    ),
    RepetitionCase(
        "lichess-9f9ubkjf-black-winning",
        "1r2r1k1/pbQ2p2/7p/5np1/1R6/B1P5/P1PP1q1P/2KR4 b - - 7 34",
        ("e8c8", "c7e5"),
        "c8e8",
        False,
        ("e5c7",),
    ),
    # Color mirror of the black-winning game above checks the same delayed
    # draw with White to move and a clear winning alternative.
    RepetitionCase(
        "lichess-9f9ubkjf-white-mirror",
        "2kr4/p1pp1Q1p/b1p5/1r6/5NP1/7P/PBq2P2/1R2R1K1 w - - 7 34",
        ("e1c1", "c2e4"),
        "c1e1",
        False,
        ("e4c2",),
    ),
    RepetitionCase(
        "lichess-pgjvtdii-white-winning",
        "r7/6R1/3kp3/2p1p3/P3P3/1PK2P2/6PP/8 w - - 6 37",
        ("g7g6", "a8b8"),
        "g6g7",
        False,
        ("b8a8",),
    ),
    RepetitionCase(
        "rook-white-losing",
        "R6k/8/8/4q3/8/8/8/6K1 b - - 0 1",
        ("h8h7", "a8a1", "h7h8"),
        "a1a8",
        True,
    ),
    RepetitionCase(
        "rook-black-losing",
        "6k1/8/8/8/4Q3/8/8/r6K w - - 0 1",
        ("h1h2", "a1a8", "h2h1"),
        "a8a1",
        True,
    ),
    RepetitionCase(
        "queen-white-losing",
        "8/Q6k/2r5/3q4/8/8/8/6K1 b - - 0 1",
        ("h7h6", "a7a1", "h6h7"),
        "a1a7",
        True,
    ),
    RepetitionCase(
        "queen-black-losing",
        "1k6/8/8/8/4Q3/5R2/K6q/8 w - - 0 1",
        ("a2a3", "h2h8", "a3a2"),
        "h8h2",
        True,
    ),
    RepetitionCase(
        "knight-white-losing",
        "7k/8/8/4q3/8/N7/8/6K1 b - - 0 1",
        ("h8h7", "a3b1", "h7h8"),
        "b1a3",
        True,
    ),
)
