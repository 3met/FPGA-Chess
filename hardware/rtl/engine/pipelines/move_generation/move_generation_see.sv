// Combinational bounded static exchange evaluation for the noisy lane.
import chess_defs::*;
import chess_helpers::*;
import move_generation_defs::*;

module move_generation_see (
    input Color turn,
    input PieceType attacker,
    input PieceType victim,
    input logic is_knight,
    input Direction lane,
    input RayRecord rays[8],
    input Tile knights[8],
    output logic nonnegative
);
    logic [4:0] enemy_classes;
    logic friendly_defender;
    logic [3:0] recapturer_value;

    // Test a visible ray occupant as a potential defender or recapturer.
    function automatic logic ray_piece_attacks(
        input Tile source,
        input Direction dir,
        input logic [2:0] distance
    );
        // Piece type encodings select disjoint movement rules.
        unique case (source.piece_type)
            PAWN: return distance == 0 && ((source.piece_color == WHITE
                    && (dir == SOUTH_WEST || dir == SOUTH_EAST))
                || (source.piece_color == BLACK
                    && (dir == NORTH_WEST || dir == NORTH_EAST)));
            BISHOP: return is_diagonal_direction(dir);
            ROOK: return is_cardinal_direction(dir);
            QUEEN: return 1'b1;
            KING: return distance == 0;
            SPARE_PIECE: return 1'bx;
            default: return 1'b0;
        endcase
    endfunction

    // Use small integer material values for the bounded exchange.
    function automatic logic [3:0] exchange_value(input PieceType piece);
        // Piece value groups contain distinct piece encodings.
        unique case (piece)
            PAWN: return 4'd1;
            KNIGHT, BISHOP: return 4'd3;
            ROOK: return 4'd5;
            QUEEN: return 4'd9;
            KING: return 4'd15;
            default: return 4'd0;
        endcase
    endfunction

    // Exclude the moving piece from the destination's visible defenders.
    always_comb begin
        enemy_classes = '0;
        friendly_defender = 1'b0;
        for (int dir = 0; dir < 8; dir++) begin
            automatic Tile tile = rays[dir].tile;
            if ((is_knight || lane != Direction'(dir))
                    && tile.piece_type != NULL_PIECE
                    && ray_piece_attacks(tile, Direction'(dir), rays[dir].distance)) begin
                if (tile.piece_color == turn) friendly_defender = 1'b1;
                else begin
                    // Each piece encoding belongs to only one exchange-value class.
                    unique case (tile.piece_type)
                        PAWN: enemy_classes[0] = 1'b1;
                        KNIGHT, BISHOP: enemy_classes[1] = 1'b1;
                        ROOK: enemy_classes[2] = 1'b1;
                        QUEEN: enemy_classes[3] = 1'b1;
                        KING: enemy_classes[4] = 1'b1;
                        default: ;
                    endcase
                end
            end
        end
        for (int dir = 0; dir < 8; dir++) begin
            automatic Tile tile = knights[dir];
            if ((!is_knight || lane != Direction'(dir))
                    && tile.piece_type == KNIGHT) begin
                if (tile.piece_color == turn) friendly_defender = 1'b1;
                else enemy_classes[1] = 1'b1;
            end
        end
    end

    // Compare the capture with the cheapest visible recapture and one reply.
    always_comb begin
        // Several attacker classes may coexist; select the least valuable class first.
        priority case (1'b1)
            (enemy_classes[0]): recapturer_value = 4'd1;
            (enemy_classes[1]): recapturer_value = 4'd3;
            (enemy_classes[2]): recapturer_value = 4'd5;
            (enemy_classes[3]): recapturer_value = 4'd9;
            default: recapturer_value = 4'd15;
        endcase
        nonnegative = exchange_value(attacker) <= exchange_value(victim)
            || enemy_classes == '0
            || (friendly_defender && 5'(exchange_value(victim)) + 5'(recapturer_value)
                >= 5'(exchange_value(attacker)));
    end
endmodule : move_generation_see
