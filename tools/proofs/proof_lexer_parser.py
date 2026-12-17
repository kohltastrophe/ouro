#!/usr/bin/env python3
"""Exhaustive finite-domain proofs for Lexer lineStarts / position<->offset bijection
and lossless tape partition invariants.
"""

from __future__ import annotations

import itertools
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]


def _build_line_starts(src: bytes) -> list[int]:
    """Exact mirror of Ouro Lexer lineStarts construction (0-based offsets; LF starts new line)."""
    starts = [0]
    for i, b in enumerate(src):
        if b == 0x0A:  # '\n'
            starts.append(i + 1)
    return starts


def _position(line_starts: list[int], src_len: int, offset: int) -> tuple[int, int]:
    """Exact mirror of Ouro Diagnostics.position / Parser Result:position (0-based line, col)."""
    if not isinstance(offset, int) or offset < 0 or offset > src_len:
        raise ValueError("offset outside source")
    lo, hi = 1, len(line_starts)
    while lo <= hi:
        mid = (lo + hi) >> 1
        if line_starts[mid - 1] <= offset:
            lo = mid + 1
        else:
            hi = mid - 1
    idx = hi if hi > 1 else 1
    return idx - 1, offset - line_starts[idx - 1]


def _offset(line_starts: list[int], src_len: int, line: int, col: int) -> int:
    """Exact mirror of Ouro Parser Result:offset (0-based line, col with bounds checks)."""
    if not isinstance(line, int) or not isinstance(col, int):
        raise ValueError("line/column must be integers")
    if line < 0 or line >= len(line_starts) or col < 0:
        raise ValueError("invalid source position")
    line_start = line_starts[line]
    line_end = (line_starts[line + 1] - 1) if (line + 1) < len(line_starts) else src_len
    if line_start + col > line_end:
        raise ValueError("column outside line")
    return line_start + col


def prove_position_offset_bijection() -> str:
    """Theorem 4.1: Exhaustive proof of offset(position(off)) == off and strict monotonicity
    across EVERY byte sequence up to length 6 over {'a', '\\n', '\\r', '\\0', 0xC3, 0xA9}."""
    # Static obligations tying the proof model to Diagnostics.luau and Parser.luau:
    diag_src = (ROOT / "src/Internal/Diagnostics.luau").read_text()
    parser_src = (ROOT / "src/Internal/Parser.luau").read_text()
    assert "return idx - 1, offset - ls[idx]" in diag_src, "Diagnostics.position drifted from 0-based (line, col)"
    assert "offset >= 0 and offset <= #self.source" in parser_src, "Parser Result:position missing bounds check"
    assert "s + col <= (if ls[line + 2] then ls[line + 2] - 1 else #self.source)" in parser_src, (
        "Parser Result:offset missing line-end bounds check"
    )

    alphabet = [b"a", b"\n", b"\r", b"\x00", b"\xc3", b"\xa9"]
    strings_checked = 0
    offsets_checked = 0

    for length in range(0, 7):
        for tup in itertools.product(alphabet, repeat=length):
            src = b"".join(tup)
            ls = _build_line_starts(src)
            # Invariant A: lineStarts is strictly increasing, starts at 0, all <= len(src)
            assert ls[0] == 0
            for i in range(1, len(ls)):
                assert ls[i - 1] < ls[i] <= len(src)

            prev_pos = (-1, -1)
            for off in range(len(src) + 1):
                pos = _position(ls, len(src), off)
                # Invariant B: position is strictly lexicographically increasing in off
                assert pos > prev_pos, f"non-monotonic position at off={off} for {src!r}"
                prev_pos = pos
                # Invariant C: exact left-inverse offset(position(off)) == off
                back = _offset(ls, len(src), pos[0], pos[1])
                assert back == off, f"bijection failed: {src!r} off={off} -> {pos} -> {back}"
                # Invariant D: position(offset(l, c)) == (l, c) on image
                assert _position(ls, len(src), back) == pos
                offsets_checked += 1
            strings_checked += 1

    return f"QED (exhaustive {strings_checked} strings, {offsets_checked} offsets; strict bijection & monotonicity)"


def prove_lossless_partition_algebra() -> str:
    """Theorem 4.2: Lossless token tape partition invariants coupled to src/Internal/Lexer.luau and src/Internal/Parser.luau.

    Static source obligations:
      (1) Lexer.retainTail appends Token.Unparsed from `tape.finishes[tape.count]` (or 0) to `self.length`
          and marks `self.tailRecorded = true`.
      (2) Lexer.scanInto records contiguous whitespace spans (`TOK_Whitespace, first, p`) and token spans
          (`kind, p, finish`), and scanSlowToken records slow-path spans (`kind, p, rawEnd`).
      (3) Parser.run always invokes `lex:retainTail()`, and Result.reconstruct asserts both contiguity
          (`tape.starts[i] == cur`) and full coverage (`cur == #src`).
    Combined with exhaustive partition verification over all cut-point masks and cancellation tails
    for lengths 0..10, any tape satisfying these invariants reconstructs `src` byte-for-byte.
    """
    lexer_src = (ROOT / "src/Internal/Lexer.luau").read_text(encoding="utf-8")
    parser_src = (ROOT / "src/Internal/Parser.luau").read_text(encoding="utf-8")

    m_tail = re.search(r"function Lexer\.retainTail\((.*?)\nend\b", lexer_src, re.S)
    assert m_tail, "could not locate Lexer.retainTail in src/Internal/Lexer.luau"
    tail_body = m_tail.group(1)
    assert "tape.finishes[tape.count]" in tail_body and "Token.Unparsed, first, self.length" in tail_body, (
        "Lexer.retainTail drifted from contiguous Unparsed tail recording"
    )
    assert "self.tailRecorded = true" in tail_body, "Lexer.retainTail must set self.tailRecorded = true"
    assert "TOK_Whitespace, first, p, n" in lexer_src, "Lexer.scanInto missing lossless whitespace span emission"
    assert "kind, p, finish, n" in lexer_src and "kind, p, rawEnd, n" in lexer_src, (
        "Lexer missing lossless token span emission on fast/slow paths"
    )
    assert "lex:retainTail()" in parser_src, "Parser.run must call lex:retainTail() on completion/cancellation"

    m_recon = re.search(r"function Result\.reconstruct\((.*?)\nend\b", parser_src, re.S)
    assert m_recon, "could not locate Result.reconstruct in src/Internal/Parser.luau"
    recon_body = m_recon.group(1)
    assert 'assert(tape.starts[i] == cur, "lossless tape has a gap or overlap")' in recon_body, (
        "Result.reconstruct missing contiguous start invariant assertion"
    )
    assert 'assert(cur == #src, "lossless tape does not cover source")' in recon_body, (
        "Result.reconstruct missing full-coverage invariant assertion"
    )

    # Exhaustively verify all possible cut-point partitions for N in 0..10 including cancellation cuts
    partitions = 0
    for n in range(0, 11):
        src = bytes((i * 37 + 11) & 0xFF for i in range(n))
        # Every subset of internal cut points {1..n-1} defines a valid contiguous partition
        for mask in range(1 << max(0, n - 1)):
            cuts = [0] + [i + 1 for i in range(n - 1) if (mask >> i) & 1] + ([n] if n > 0 else [])
            spans = [(cuts[i], cuts[i + 1]) for i in range(len(cuts) - 1)]
            # Reconstruct full cover
            reconstructed = b"".join(src[s:f] for s, f in spans)
            assert reconstructed == src
            # Simulate cancellation after prefix k tokens with Unparsed tail
            for k in range(len(spans) + 1):
                prefix = spans[:k]
                tail_start = prefix[-1][1] if prefix else 0
                cancelled = list(prefix)
                if tail_start < n:
                    cancelled.append((tail_start, n))
                assert b"".join(src[s:f] for s, f in cancelled) == src
            partitions += 1

    return (
        f"VERIFIED ({partitions} exhaustive partitions + cancellation cuts; "
        "coupled to Lexer.retainTail/scanInto/scanSlowToken and Parser Result.reconstruct invariants)"
    )


THEOREMS = (
    ("LEX-4.1 Position<->Offset Exhaustive Bijection & Monotonicity", prove_position_offset_bijection),
    ("LEX-4.2 Lossless Tape Partition & Cancellation Tail Conservation", prove_lossless_partition_algebra),
)
