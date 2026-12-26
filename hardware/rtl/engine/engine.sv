// FPGA-Chess
// Complete vendor-neutral engine core.

import engine_defs::*;
import tt_defs::*;

module engine #(
    parameter logic [63:0] BUILD_ID = 64'h0000_0000_0000_0000,
    parameter int CLOCK_FREQ = 100_000_000
) (
    input logic clk,
    input logic tt_memory_clk,
    input logic tt_memory_rst_n,
    input logic rst_n,
    input logic [7:0] rx_data,
    input logic rx_valid,
    output logic rx_ready,
    output logic [7:0] tx_data,
    output logic tx_valid,
    input logic tx_ready,
    output logic error_flag,
    input logic tt_memory_ready,
    input logic tt_memory_error,
    output logic tt_mem_req_valid,
    input logic tt_mem_req_ready,
    output logic tt_mem_req_write,
    output TTWordAddress tt_mem_req_address,
    output TTBurstLength tt_mem_req_length,
    output logic tt_mem_write_valid,
    input logic tt_mem_write_ready,
    output logic [15:0] tt_mem_write_data,
    output logic tt_mem_write_last,
    input logic tt_mem_read_valid,
    output logic tt_mem_read_ready,
    input logic [15:0] tt_mem_read_data,
    input logic tt_mem_read_last,
    input logic tt_mem_done_valid,
    output logic tt_mem_done_ready,
    input logic tt_mem_done_error
);

    logic controller_req_valid;
    logic controller_req_ready;
    EngineControllerRequest controller_req;
    logic controller_resp_valid;
    logic controller_resp_ready;
    EngineControllerResponse controller_resp;
    logic [7:0] debug_stat_address;
    logic [39:0] debug_stat_value;

    engine_command_layer #(
        .BUILD_ID(BUILD_ID),
        .CLOCK_FREQ(CLOCK_FREQ)
    ) command_layer (
        .clk(clk),
        .rst_n(rst_n),
        .rx_data, .rx_valid, .rx_ready,
        .tx_data, .tx_valid, .tx_ready,
        .error_flag,
        .search_req_valid(controller_req_valid),
        .search_req_ready(controller_req_ready),
        .search_req(controller_req),
        .search_resp_valid(controller_resp_valid),
        .search_resp_ready(controller_resp_ready),
        .search_resp(controller_resp),
        .debug_stat_address(debug_stat_address),
        .debug_stat_value(debug_stat_value)
    );

    search #(
        .CLOCK_FREQ(CLOCK_FREQ)
    ) controller (
        .clk(clk),
        .rst_n(rst_n),

        .req_valid(controller_req_valid),
        .req_ready(controller_req_ready),
        .req(controller_req),

        .resp_valid(controller_resp_valid),
        .resp_ready(controller_resp_ready),
        .resp(controller_resp),

        .debug_stat_address(debug_stat_address),
        .debug_stat_value(debug_stat_value),

        .tt_memory_clk(tt_memory_clk),
        .tt_memory_rst_n(tt_memory_rst_n),
        .tt_memory_ready(tt_memory_ready),
        .tt_memory_error(tt_memory_error),

        .tt_mem_req_valid(tt_mem_req_valid),
        .tt_mem_req_ready(tt_mem_req_ready),
        .tt_mem_req_write(tt_mem_req_write),
        .tt_mem_req_address(tt_mem_req_address),
        .tt_mem_req_length(tt_mem_req_length),

        .tt_mem_write_valid(tt_mem_write_valid),
        .tt_mem_write_ready(tt_mem_write_ready),
        .tt_mem_write_data(tt_mem_write_data),
        .tt_mem_write_last(tt_mem_write_last),

        .tt_mem_read_valid(tt_mem_read_valid),
        .tt_mem_read_ready(tt_mem_read_ready),
        .tt_mem_read_data(tt_mem_read_data),
        .tt_mem_read_last(tt_mem_read_last),

        .tt_mem_done_valid(tt_mem_done_valid),
        .tt_mem_done_ready(tt_mem_done_ready),
        .tt_mem_done_error(tt_mem_done_error)
    );

endmodule : engine
