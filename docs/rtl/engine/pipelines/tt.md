# Transposition-table pipeline

Search sends both lookup and store requests to `tt_pipeline`. It owns the engine-clock cache, routes probe results back to threads, and publishes accepted replacements. The cache bank stores individual ways, the replacement module selects which way to update, and the CDC bridge handles external-memory traffic. [tt_pipeline.sv](../../../../hardware/rtl/engine/pipelines/tt/tt_pipeline.sv) · [Memory path](tt-memory.md)

The TT shares scores and move-ordering hints between threads. Stores and cache fills are best-effort, so search can continue when their queues fill.

## Entries and Lookup

An entry is a complete group of three ways. Each way stores a configurable position tag, signed evaluation score, searched depth, bound type, relative search age, and source/destination squares. Logical width derives from the sum of these field types. Each external way is independently padded to the memory-word boundary; entry count derives from memory capacity and the resulting three-way footprint. An invalid bound identifies an empty way.

A probe carries the full Zobrist key, thread identity, requested depth/window, and root-relative ply. Every accepted probe returns one response tagged for its thread. A hit requires a valid bound and matching position tag in any way; age does not invalidate older search results. The two-way set-associative cache stores individual TT ways. Cache misses read the complete external entry. Compact tags can admit false hits between positions sharing the same external entry and tag.

Matching scores are restored from node-relative mate distance to the requesting root ply. The search controller checks depth and bound before accepting a cutoff. Root hits provide move ordering only. Scores are also withheld when the current halfmove clock plus remaining search depth reaches the fifty-move boundary, because the position key does not encode that clock. Nodes whose clock already reaches that boundary, including searched roots, do not publish TT entries; their clock-dependent scores could otherwise be reused after position replacement with a lower clock. Clock-resetting children remain eligible to publish. Repetition-sensitive cutoff validation remains described in [search-design.md](../../../architecture/search-design.md).

## Moves

TT moves store only the starting and ending square. Equal squares encode an omitted move, which is impossible for a legal standard-chess move. Decoding supplies queen promotion; ordinary moves ignore that field. The search producer checks the source board to omit an underpromotion move while retaining its score, depth, bound, and tag.

## Replacement

The age counter advances once per root search and wraps modularly. One replacement datapath serves both cache-hit stores and complete external store responses; cache-hit stores have priority. Registers separate the cache comparison, replacement, and publication stages without an intervening store-hit FIFO.

When a valid way matches the incoming position tag, only that way can change. An accepted replacement retains its existing move when the incoming move is omitted; an explicit incoming move takes precedence. Moves are never inherited from a different position. Replacement permits a deeper result, an allowed equal-depth refresh, or a result from a newer search within the configured depth tolerance. Equal-depth bounds cannot displace an exact result; another exact result can refresh it.

When no way matches, an empty way is preferred. Otherwise the victim minimizes signed `depth - 8 * relative_age`, following [Stockfish's depth-minus-age policy](https://github.com/official-stockfish/Stockfish/blob/master/src/tt.cpp). Ties choose the first way. The other two ways are preserved. An accepted replacement publishes only the selected updated way to the cache and external memory.

Victim quality is compared in parallel with stable lowest-way tie breaking. Replacement permission and retained move hints use the first matching way directly, so victim-quality selection does not feed store publication validity.

## Reset and New Game

Reset serially invalidates both slots in every cache set and initializes LRU state. The external controller invalidates each way before releasing readiness. New Game stops new requests, drains outstanding metadata and memory traffic, clears one validity-containing memory word per way through a CDC toggle handshake, and sweeps cached ways. These serial operations minimize area.

Pipeline payloads are initialized by their first accepted transaction; reset clears their validity instead of driving wide request and response buses. Response data is meaningful only while response-valid is asserted.
