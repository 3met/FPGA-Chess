// Cross the engine's two byte streams to the physical UART clock domain.
// RX stays live during BREAK. The board resets TX and the engine in response.
module uart #(
    parameter int BAUD_RATE = 2_000_000,
    parameter int UART_CLOCK_FREQ = 100_000_000,
    parameter int FIFO_DEPTH = 1024,
    parameter int BREAK_BIT_COUNT = 20
) (
    input logic clk, uart_clk,
    input logic engine_rst_n, uart_rst_n,
    input logic tx_engine_rst_n, tx_uart_rst_n,
    input logic uart_rx,
    output logic uart_tx,

    output logic [7:0] rx_data,
    output logic rx_valid,
    input logic rx_ready,
    input logic [7:0] tx_data,
    input logic tx_valid,
    output logic tx_ready,

    output logic remote_reset,
    output logic error
);

    logic [7:0] uart_rx_stream;
    logic uart_rx_valid;
    logic uart_violation;
    logic break_active_uart;
    logic rx_fifo_full;
    logic rx_fifo_empty;
    logic rx_fifo_wr_en;
    logic rx_fifo_rd_en;
    logic uart_error_latched;
    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic uart_error_engine_meta;
    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic uart_error_engine_sync;

    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic break_engine_meta;
    (* ASYNC_REG = "TRUE", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
    logic break_engine_sync;
    logic engine_fifo_rst_n;
    logic uart_fifo_rst_n;

    // A BREAK clears each FIFO side in its local domain and keeps the read
    // side clear once the synchronized BREAK reaches the engine clock.
    assign engine_fifo_rst_n = engine_rst_n && !break_engine_sync;
    assign uart_fifo_rst_n = uart_rst_n && !break_active_uart;

    uart_receiver #(
        .BAUD_RATE(BAUD_RATE),
        .CLOCK_FREQ(UART_CLOCK_FREQ),
        .BREAK_BIT_COUNT(BREAK_BIT_COUNT)
    ) uart_receiver_inst (
        .clk(uart_clk),
        .rst_n(uart_rst_n),
        .uart_rx(uart_rx),
        .rx_stream(uart_rx_stream),
        .rx_stream_valid(uart_rx_valid),
        .uart_violation(uart_violation),
        .break_active(break_active_uart)
    );

    assign rx_fifo_wr_en = uart_rx_valid && !rx_fifo_full && !break_active_uart;
    assign rx_valid = engine_fifo_rst_n && !rx_fifo_empty;
    assign rx_fifo_rd_en = rx_valid && rx_ready;

    async_fifo #(
        .DATA_WIDTH(8),
        .DEPTH(FIFO_DEPTH)
    ) rx_fifo (
        .wr_clk(uart_clk),
        .wr_rst_n(uart_fifo_rst_n),
        .wr_en(rx_fifo_wr_en),
        .wr_data(uart_rx_stream),
        .full(rx_fifo_full),
        .rd_clk(clk),
        .rd_rst_n(engine_fifo_rst_n),
        .rd_en(rx_fifo_rd_en),
        .wr_empty(), .wr_free(),
        .rd_data(rx_data),
        .empty(rx_fifo_empty)
    );

    // Synchronize the two persistent UART status levels into the engine domain.
    always_ff @(posedge clk) begin
        if (!engine_rst_n) begin
            break_engine_meta <= 1'b0;
            break_engine_sync <= 1'b0;
            uart_error_engine_meta <= 1'b0;
            uart_error_engine_sync <= 1'b0;
        end else begin
            break_engine_meta <= break_active_uart;
            break_engine_sync <= break_engine_meta;
            uart_error_engine_meta <= uart_error_latched;
            uart_error_engine_sync <= uart_error_engine_meta;
        end
    end

    // A lost or malformed byte invalidates the stream until BREAK.
    always_ff @(posedge uart_clk) begin
        if (!uart_rst_n || break_active_uart) begin
            uart_error_latched <= 1'b0;
        end else if (uart_violation || (uart_rx_valid && rx_fifo_full)) begin
            uart_error_latched <= 1'b1;
        end
    end

    // Keep the engine-side fault latched through synchronization delays.
    always_ff @(posedge clk) begin
        if (!engine_rst_n || break_engine_sync) begin
            error <= 1'b0;
        end else if (uart_error_engine_sync) begin
            error <= 1'b1;
        end
    end

    // Keep every downstream domain reset for the full BREAK instead of
    // relying on a one-cycle pulse to cross unrelated clocks.
    assign remote_reset = break_engine_sync;

    // Accept exactly one byte per engine-side transfer. Only the transmitter
    // advances the read pointer in the UART domain.
    logic tx_fifo_full;
    logic [7:0] uart_tx_stream;
    logic tx_fifo_empty;
    logic tx_fifo_rd_en;
    logic uart_tx_ready;

    assign tx_ready = tx_engine_rst_n && !tx_fifo_full;

    async_fifo #(
        .DATA_WIDTH(8),
        .DEPTH(FIFO_DEPTH)
    ) tx_fifo (
        .wr_clk(clk),
        .wr_rst_n(tx_engine_rst_n),
        .wr_en(tx_valid && tx_ready),
        .wr_data(tx_data),
        .full(tx_fifo_full),
        .rd_clk(uart_clk),
        .rd_rst_n(tx_uart_rst_n),
        .rd_en(tx_fifo_rd_en),
        .wr_empty(), .wr_free(),
        .rd_data(uart_tx_stream),
        .empty(tx_fifo_empty)
    );

    assign tx_fifo_rd_en = uart_tx_ready && !tx_fifo_empty;

    uart_transmitter #(
        .BAUD_RATE(BAUD_RATE),
        .CLOCK_FREQ(UART_CLOCK_FREQ)
    ) uart_transmitter_inst (
        .clk(uart_clk),
        .rst_n(tx_uart_rst_n),
        .tx_stream(uart_tx_stream),
        .tx_stream_valid(!tx_fifo_empty),
        .ready(uart_tx_ready),
        .uart_tx(uart_tx)
    );

endmodule : uart
