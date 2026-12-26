`timescale 1ns/1ps

// Constant folding must preserve signed phase shifts on every simulator.
module tb_profile_clocks;
    `include "hardware/tb/profile/clock_math.svh"
    localparam int ADVANCED_PHASE = normalized_phase_ps(-100, 16666);
    localparam int DELAYED_PHASE = normalized_phase_ps(200, 7500);
    localparam int MULTI_PERIOD_PHASE = normalized_phase_ps(-15100, 7500);
    localparam int FULL_PERIOD_PHASE = normalized_phase_ps(-7500, 7500);
    localparam int ZERO_PHASE = normalized_phase_ps(0, 7500);
    localparam int SLOW_CLOCK_HIGH = clock_high_ps(1000000000, 55);
    localparam int FRACTIONAL_HIGH = clock_high_ps(16666, 45);
    localparam int MINIMUM_DUTY_HIGH = clock_high_ps(1000, 1);
    `include "hardware/tb/checks.svh"

    initial begin
        check(ADVANCED_PHASE == 16566, "negative phase");
        check(DELAYED_PHASE == 200, "positive phase");
        check(MULTI_PERIOD_PHASE == 7400, "negative phase spanning multiple periods");
        check(FULL_PERIOD_PHASE == 0, "whole-period phase");
        check(ZERO_PHASE == 0, "zero phase");
        check(SLOW_CLOCK_HIGH == 550000000, "slow clock duty overflow");
        check(FRACTIONAL_HIGH == 7500, "fractional high time rounding");
        check(MINIMUM_DUTY_HIGH == 10, "minimum duty");
        finish_test();
    end
endmodule
