// By Emet Behrendt

// Receives UART RX one bit at a time and emits valid data bytes.
module uart_receiver #(
    parameter int BAUD_RATE = 2_000_000,
    parameter int CLOCK_FREQ = 100_000_000,
    parameter int BREAK_BIT_COUNT = 20
) (
    input logic clk,
    input logic rst_n,
    input logic uart_rx,
    output logic [7:0] rx_stream,
    output logic rx_stream_valid,
    output logic uart_violation,
    output logic break_active
);

    localparam int CLKS_PER_BIT = (CLOCK_FREQ + (BAUD_RATE / 2)) / BAUD_RATE;
    localparam int HALF_BIT_CLKS = CLKS_PER_BIT / 2;
    localparam int BREAK_CLKS = CLKS_PER_BIT * BREAK_BIT_COUNT;
    localparam int TIMER_BITS = $clog2(CLKS_PER_BIT + 1);
    localparam int BREAK_TIMER_BITS = $clog2(BREAK_CLKS + 1);

    initial begin
        if (BAUD_RATE <= 0) begin
            $error("uart_receiver BAUD_RATE must be positive");
        end
        if (CLOCK_FREQ <= 0) begin
            $error("uart_receiver CLOCK_FREQ must be positive");
        end
        if (CLKS_PER_BIT < 4) begin
            $error("uart_receiver needs at least 4 clocks per UART bit");
        end
        if (BREAK_BIT_COUNT < 10) begin
            $error("uart_receiver BREAK_BIT_COUNT must cover at least one UART frame");
        end
    end

    typedef enum logic [1:0] {
        UART_IDLE,
        UART_START,
        UART_DATA,
        UART_STOP
    } UartRxStageType;

    UartRxStageType uart_stage;
    logic [TIMER_BITS-1:0] rx_timer;
    logic [BREAK_TIMER_BITS-1:0] low_timer;
    logic [2:0] rx_data_pos;
    logic [7:0] rx_shift;
    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic uart_rx_meta, uart_rx_sync;
    logic [1:0] sample_high_count;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            uart_rx_meta <= 1'b1;
            uart_rx_sync <= 1'b1;
        end else begin
            uart_rx_meta <= uart_rx;
            uart_rx_sync <= uart_rx_meta;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            low_timer <= '0;
        end else if (uart_rx_sync) begin
            low_timer <= '0;
        end else if (low_timer != BREAK_TIMER_BITS'(BREAK_CLKS)) begin
            low_timer <= low_timer + BREAK_TIMER_BITS'(1);
        end
    end

    assign break_active = (low_timer == BREAK_TIMER_BITS'(BREAK_CLKS));

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            uart_stage <= UART_IDLE;
            rx_timer <= '0;
            rx_data_pos <= '0;
            rx_shift <= '0;
            sample_high_count <= '0;
            rx_stream <= '0;
            rx_stream_valid <= 1'b0;
            uart_violation <= 1'b0;
        end else begin
            rx_stream_valid <= 1'b0;
            uart_violation <= 1'b0;

            if (break_active) begin
                uart_stage <= UART_IDLE;
                rx_timer <= '0;
                rx_data_pos <= '0;
                rx_shift <= '0;
                sample_high_count <= '0;
            end else begin
                // UART state encodings are mutually exclusive; default retains idle/recovery behavior.
                unique case (uart_stage)
                    UART_IDLE: begin
                        rx_timer <= '0;
                        rx_data_pos <= '0;
                        sample_high_count <= '0;
                        if (!uart_rx_sync) begin
                            uart_stage <= UART_START;
                        end
                    end

                    UART_START: begin
                        // Majority vote three samples around the start-bit center.
                        if (rx_timer == TIMER_BITS'(HALF_BIT_CLKS - 2)) begin
                            sample_high_count <= {1'b0, uart_rx_sync};
                        end else if (rx_timer == TIMER_BITS'(HALF_BIT_CLKS - 1)) begin
                            sample_high_count <= sample_high_count + {1'b0, uart_rx_sync};
                        end
                        if (rx_timer == TIMER_BITS'(HALF_BIT_CLKS)) begin
                            rx_timer <= '0;
                            sample_high_count <= '0;
                            if ((sample_high_count + {1'b0, uart_rx_sync}) < 2) begin
                                uart_stage <= UART_DATA;
                                rx_data_pos <= '0;
                            end else begin
                                uart_stage <= UART_IDLE;
                            end
                        end else begin
                            rx_timer <= rx_timer + TIMER_BITS'(1);
                        end
                    end

                    UART_DATA: begin
                        // Sample each data bit three times near its center to reject
                        // isolated input glitches without changing the baud timing.
                        if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 3)) begin
                            sample_high_count <= {1'b0, uart_rx_sync};
                        end else if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 2)) begin
                            sample_high_count <= sample_high_count + {1'b0, uart_rx_sync};
                        end
                        if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 1)) begin
                            rx_timer <= '0;
                            sample_high_count <= '0;
                            rx_shift[rx_data_pos] <=
                                (sample_high_count + {1'b0, uart_rx_sync}) >= 2;
                            rx_data_pos <= rx_data_pos + 3'd1;
                            if (rx_data_pos == 3'd7) begin
                                uart_stage <= UART_STOP;
                            end
                        end else begin
                            rx_timer <= rx_timer + TIMER_BITS'(1);
                        end
                    end

                    UART_STOP: begin
                        if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 3)) begin
                            sample_high_count <= {1'b0, uart_rx_sync};
                        end else if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 2)) begin
                            sample_high_count <= sample_high_count + {1'b0, uart_rx_sync};
                        end
                        if (rx_timer == TIMER_BITS'(CLKS_PER_BIT - 1)) begin
                            uart_stage <= UART_IDLE;
                            rx_timer <= '0;
                            sample_high_count <= '0;
                            if ((sample_high_count + {1'b0, uart_rx_sync}) >= 2) begin
                                rx_stream <= rx_shift;
                                rx_stream_valid <= 1'b1;
                            end else begin
                                uart_violation <= 1'b1;
                            end
                        end else begin
                            rx_timer <= rx_timer + TIMER_BITS'(1);
                        end
                    end

                    default: begin
                        uart_stage <= UART_IDLE;
                        rx_timer <= '0;
                        rx_data_pos <= '0;
                        sample_high_count <= '0;
                    end
                endcase
            end
        end
    end

endmodule : uart_receiver
