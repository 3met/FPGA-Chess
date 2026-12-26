// Include once inside each bench so its counters are local to the instance.
int pass_count = 0;
int fail_count = 0;

// Unknown results must fail just like a false comparison.
task automatic check(input logic condition, input string label);
    if (condition === 1'b1) pass_count++;
    else begin
        fail_count++;
        $error("[FAIL] %m at %0t: %s", $time, label);
    end
endtask

// Both simulation backends require a nonempty, successful run.
task automatic finish_test();
    $display("Pass Count: %0d", pass_count);
    $display("Fail Count: %0d", fail_count);
    if (fail_count != 0 || pass_count == 0) $fatal(1, "%m failed or ran no checks");
    $finish;
endtask
