module tb_mem_control;
    import rv32_ooo_pkg::*;
    import mem_pkg::*;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    localparam int WATCHDOG_CYCLES = 128;
    logic quiesce, drained, force_reset_req, mem_fatal, mem_error;

    backend_memory_if be();
    data_memory_if bus();
    memory_subsystem_top #(
        .MAX_WB_RETRIES(1), .DRAIN_TIMEOUT_CYCLES(WATCHDOG_CYCLES)
    ) dut (
        .clk_i(clk), .rst_ni(rst_n), .backend_if(be), .main_mem_if(bus),
        .misaligned_o(), .mem_error_o(mem_error), .quiesce_i(quiesce),
        .drained_o(drained), .force_reset_req_o(force_reset_req), .mem_fatal_o(mem_fatal)
    );
    mem_model #(.READY_PCT(100), .MAX_LATENCY(2)) mem (.clk_i(clk), .rst_ni(rst_n), .bus(bus));

    rob_tag_t next_tag;

    always @(posedge clk) begin
        if (rst_n && (quiesce || force_reset_req || mem_fatal) && be.issue_ready)
            $fatal(1, "New backend issue was allowed during shutdown");
    end

    task automatic reset_system();
        @(negedge clk);
        rst_n = 0;
        quiesce = 0;
        next_tag = '0;
        be.issue_valid = 0;
        be.issue_uop = '0;
        be.source_1 = 0;
        be.source_2 = 0;
        be.rob_head_tag = '0;
        be.result_ready = 0;
        repeat (3) @(negedge clk);
        if (force_reset_req || mem_fatal || mem_error || bus.response_valid)
            $fatal(1, "Shared reset did not clear status and the pending response");
        rst_n = 1;
    endtask

    task automatic issue_word(input bit store, input word_t addr,
                              input word_t data, output rob_tag_t tag);
        @(negedge clk);
        tag = next_tag;
        next_tag = increment_rob_tag(next_tag, 2'd1);
        be.issue_uop = '0;
        be.issue_uop.decoded.mem_cmd = store ? MEM_STORE : MEM_LOAD;
        be.issue_uop.decoded.mem_size = MEM_WORD;
        be.issue_uop.rob_tag = tag;
        be.issue_uop.has_destination = !store;
        be.rob_head_tag = tag;
        be.source_1 = addr;
        be.source_2 = data;
        be.issue_valid = 1;
        do @(posedge clk); while (!be.issue_ready);
        @(negedge clk);
        be.issue_valid = 0;
    endtask

    task automatic check_result(input rob_tag_t tag, input bit writeback, input word_t expected);
        do @(posedge clk); while (!be.result_valid);
        if (be.result.rob_tag !== tag || be.result.writeback_valid !== writeback ||
            be.result.value !== expected)
            $fatal(1, "Wrong result for tag %h, expected %h, got %h", tag, expected, be.result.value);
        @(negedge clk);
        be.result_ready = 1;
        @(posedge clk);
        @(negedge clk);
        be.result_ready = 0;
    endtask

    task automatic store_word(input word_t addr, input word_t data);
        rob_tag_t tag;
        issue_word(1, addr, data, tag);
        check_result(tag, 0, 0);
    endtask

    initial begin
        rob_tag_t tag;
        execution_result_t held_result;
        int writes_before;

        // 1. Request drain after the first word of a refill is accepted.
        reset_system();
        issue_word(0, 'h11C, 0, tag);
        do @(posedge clk); while (!(bus.request_valid && bus.request_ready));
        @(negedge clk);
        quiesce = 1;
        be.issue_uop.rob_tag = next_tag;
        be.source_1 = 'h500;
        be.issue_valid = 1;
        if (drained) $fatal(1, "Drain completed with a refill in flight");
        check_result(tag, 1, 'hA5A5_0047);
        while (!drained) @(negedge clk);
        if (mem.read_requests != 8 || force_reset_req) $fatal(1, "In-flight refill did not drain normally");
        $display("PASS 1/4 Quiesce blocked new issues and the eight-word refill finished");

        // 2. A cross-set L2 hit can finish ahead of a dirty background writeback.
        reset_system();
        store_word('h110, 'h1234_5678);
        for (int i = 0; i < 8; i++) store_word('h10 + i*'h400, 'hB000_0000 + i);
        writes_before = mem.write_requests;
        issue_word(0, 'h110, 0, tag);
        check_result(tag, 1, 'h1234_5678);
        quiesce = 1;
        while (be.busy) @(negedge clk);
        if (drained || dut.l2_req_ready) $fatal(1, "Idle LSU hid a pending L2 writeback");
        while (!drained) @(negedge clk);
        if (mem.write_requests != writes_before + 8 || force_reset_req || mem_fatal)
            $fatal(1, "Drain should wait for the whole writeback");
        $display("PASS 2/4 Drain waited for background L2 writeback after the LSU was idle");

        // 3. A backend that holds a response indefinitely prevents normal drain.
        reset_system();
        issue_word(0, 'h34C, 0, tag);
        do @(negedge clk); while (!be.result_valid);
        held_result = be.result;
        quiesce = 1;
        for (int i = 1; i <= WATCHDOG_CYCLES; i++) begin
            @(negedge clk);
            if (!be.result_valid || be.result !== held_result || drained ||
                force_reset_req !== (i == WATCHDOG_CYCLES))
                $fatal(1, "Watchdog or stalled result incorrect at cycle %0d", i);
        end
        quiesce = 0;
        repeat (3) @(negedge clk);
        if (!force_reset_req || mem_fatal) $fatal(1, "Expected a sticky drain timeout only");
        $display("PASS 3/4 A stalled drain requested a shared reset on watchdog expiry");

        // 4. The ninth conflicting store needs a dirty writeback. Fail its
        // second beat during the initial attempt and the one allowed retry.
        reset_system();
        for (int i = 0; i < 8; i++) store_word('h20 + i*'h400, 'h9307_0000 + i);
        writes_before = mem.write_requests;
        mem.fail_next('hC24, 1, 2);
        issue_word(1, 'h2020, 'h9307_0008, tag);
        while (!mem_fatal) @(negedge clk);
        repeat (10) begin
            @(negedge clk);
            if (!mem_fatal || !mem_error || be.result_valid || bus.request_valid ||
                mem.write_requests != writes_before + 4)
                $fatal(1, "Fatal writeback did not stop after exactly one retry");
        end
        reset_system();
        issue_word(0, 'h58C, 0, tag);
        check_result(tag, 1, mem.initial_word('h58C/4));
        $display("PASS 4/4 Retry exhaustion halted new issues and a shared reset recovered");

        $display("TB_MEM_CONTROL PASS");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Memory control test timeout");
    end
endmodule
