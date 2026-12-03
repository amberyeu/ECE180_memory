module tb_cache_hierarchy;
    import rv32_ooo_pkg::*;
    import mem_pkg::*;

    logic clk = 0;
    logic rst_n = 0;
    logic misaligned, mem_error;
    always #5 clk = ~clk;

    backend_memory_if be();
    data_memory_if mem_bus();
    memory_subsystem_top dut (
        .clk_i(clk), .rst_ni(rst_n), .backend_if(be), .main_mem_if(mem_bus),
        .misaligned_o(misaligned), .mem_error_o(mem_error),
        .quiesce_i(1'b0), .drained_o(), .force_reset_req_o(), .mem_fatal_o()
    );
    mem_model mem (.clk_i(clk), .rst_ni(rst_n), .bus(mem_bus));

    rob_tag_t next_tag = '0;
    int word_requests = 0;
    int l1_misses = 0;
    int l2_hits = 0;

    always @(posedge clk) begin
        if (rst_n && dut.lsu_l1_if.request_valid && dut.lsu_l1_if.request_ready)
            word_requests++;
        if (rst_n && dut.l2_req_valid && dut.l2_req_ready)
            l1_misses++;

        // The L2 line and the LSU word must transfer on the same rising edge.
        if (rst_n && dut.u_l2.promote_hit) begin
            l2_hits++;
            if (!dut.lsu_l1_if.response_valid || !dut.lsu_l1_if.response_ready)
                $fatal(1, "L2 hit did not reach the LSU in the lookup cycle");
        end
    end

    // Use the same issue and result handshakes as tb_lsu_basic.
    // Expose them separately so we can also queue stores and loads.
    task automatic issue(input bit store, input mem_size_e size, input bit uns,
                         input word_t addr, input word_t data, output rob_tag_t tag,
                         input bit at_rob_head = 0);
        renamed_uop_t uop;
        tag = next_tag;
        next_tag = increment_rob_tag(next_tag, 2'd1);
        uop = '0;
        uop.decoded.mem_cmd = store ? MEM_STORE : MEM_LOAD;
        uop.decoded.mem_size = size;
        uop.decoded.load_unsigned = uns;
        uop.has_destination = !store;
        uop.pdst = phys_reg_t'(1);
        uop.rob_tag = tag;

        @(negedge clk);
        if (at_rob_head) be.rob_head_tag = tag;
        be.issue_uop = uop;
        be.source_1 = addr;
        be.source_2 = data;
        be.issue_valid = 1;
        do @(posedge clk); while (!be.issue_ready);
        @(negedge clk);
        be.issue_valid = 0;
    endtask

    task automatic check_result(input rob_tag_t tag, input bit writeback,
                                input word_t expected, input int stall = 0);
        execution_result_t held;
        do @(posedge clk); while (!be.result_valid);
        if (be.result.rob_tag !== tag || be.result.writeback_valid !== writeback ||
            be.result.value !== expected ||
            (writeback && be.result.writeback_pdst !== phys_reg_t'(1)))
            $fatal(1, "Expected tag %h writeback %b value %h, got %h %b %h",
                   tag, writeback, expected, be.result.rob_tag,
                   be.result.writeback_valid, be.result.value);

        held = be.result;
        repeat (stall) begin
            @(posedge clk);
            if (!be.result_valid || be.result !== held) $fatal(1, "Stalled result changed");
        end
        @(negedge clk);
        be.result_ready = 1;
        @(posedge clk);
        @(negedge clk);
        be.result_ready = 0;
    endtask

    task automatic test_op(input bit store, input mem_size_e size, input bit uns,
                           input word_t addr, input word_t data, input word_t expected,
                           input bit fault = 0, input int stall = 0);
        rob_tag_t tag;
        issue(store, size, uns, addr, data, tag, 1);
        check_result(tag, !store && !fault, expected, stall);
    endtask

    task automatic test_dependencies();
        rob_tag_t store1, store2, load1, byte_store, word_load, byte_load;
        int before_requests;

        // Test 3a. Two pending stores to the same word. Forward the younger one.
        be.rob_head_tag = '1;
        before_requests = word_requests;
        issue(1, MEM_WORD, 0, 'h280, 'h1111_1111, store1);
        issue(1, MEM_WORD, 0, 'h280, 'h8012_3456, store2);
        issue(0, MEM_BYTE, 0, 'h283, 0, load1);
        check_result(load1, 1, 'hFFFF_FF80);
        if (word_requests != before_requests) $fatal(1, "Forwarding touched the cache");

        be.rob_head_tag = store1;
        check_result(store1, 0, 0);
        be.rob_head_tag = store2;
        check_result(store2, 0, 0);

        // Test 3b. Block a byte store. The word load overlaps that store, the
        // byte load at offset 3 is independent and completes first.
        be.rob_head_tag = '1;
        before_requests = word_requests;
        issue(1, MEM_BYTE, 0, 'h281, 'hEE, byte_store);
        issue(0, MEM_WORD, 0, 'h280, 0, word_load);
        issue(0, MEM_BYTE, 1, 'h283, 0, byte_load);
        check_result(byte_load, 1, 'h80);
        repeat (3) begin
            @(posedge clk);
            if (be.result_valid || word_requests != before_requests + 1)
                $fatal(1, "Overlapping load or blocked store executed early");
        end

        @(negedge clk);
        be.rob_head_tag = byte_store;
        check_result(byte_store, 0, 0);
        check_result(word_load, 1, 'h8012_EE56);
    endtask

    // A stride of 0x100 maps all 128 lines to one L1 set and four L2 sets.
    function automatic word_t stress_addr(input int line_number, input int word_number);
        return 'h2000 + line_number*'h100 + word_number*4;
    endfunction

    function automatic word_t stress_value(input int line_number, input int word_number);
        return 'hA000_0000 + line_number*16 + word_number;
    endfunction

    task automatic test_long_sequence();
        int writes_before;
        writes_before = mem.write_requests;
        // Write one new word per line on each pass, then read it back in reverse
        // line order. This revisits dirty lines after they have competed for ways.
        for (int word_number = 0; word_number < 8; word_number++) begin
            for (int line_number = 0; line_number < 128; line_number++)
                test_op(1, MEM_WORD, 0, stress_addr(line_number, word_number),
                        stress_value(line_number, word_number), 0);
            for (int line_number = 127; line_number >= 0; line_number--)
                test_op(0, MEM_WORD, 0, stress_addr(line_number, word_number),
                        0, stress_value(line_number, word_number));
        end

        // Check all words again after all passes to catch whole-line corruption.
        for (int line_number = 0; line_number < 128; line_number++)
            for (int word_number = 0; word_number < 8; word_number++)
                test_op(0, MEM_WORD, 0, stress_addr(line_number, word_number),
                        0, stress_value(line_number, word_number));
        if (mem.write_requests <= writes_before) $fatal(1, "Long test did not cause writeback");
    endtask

    initial begin
        int hits_before, misses_before, reads_before, writes_before;
        be.issue_valid = 0;
        be.result_ready = 0;
        be.issue_uop = '0;
        be.source_1 = 0;
        be.source_2 = 0;
        be.rob_head_tag = '0;
        repeat (3) @(negedge clk);
        rst_n = 1;

        // Test 1. At 0x11C, 80123456 becomes 9372A656 after the two partial stores.
        test_op(1, MEM_WORD, 0, 'h11C, 'h8012_3456, 0);
        test_op(1, MEM_BYTE, 0, 'h11D, 'hA6, 0);
        test_op(1, MEM_HALF, 0, 'h11E, 'h9372, 0);
        test_op(0, MEM_WORD, 0, 'h11C, 0, 'h9372_A656);
        test_op(0, MEM_BYTE, 0, 'h11D, 0, 'hFFFF_FFA6);
        test_op(0, MEM_BYTE, 1, 'h11D, 0, 'hA6);
        test_op(0, MEM_HALF, 0, 'h11C, 0, 'hFFFF_A656);
        test_op(0, MEM_HALF, 1, 'h11C, 0, 'hA656);
        test_op(0, MEM_HALF, 0, 'h11E, 0, 'hFFFF_9372);
        test_op(0, MEM_HALF, 1, 'h11E, 0, 'h9372);
        if (l1_misses != 1 || mem.read_requests != 8)
            $fatal(1, "Only the first access should miss");
        $display("Test 1 passed for load/store sizes, sign extension, and L1 hits");

        // Test 2. Four conflicts push the dirty line at 0x100 out of L1.
        for (int i = 1; i <= 4; i++)
            test_op(0, MEM_WORD, 0, 'h11C + i*'h400, 0,
                    mem.initial_word(('h11C + i*'h400)/4));
        hits_before = l2_hits;
        reads_before = mem.read_requests;
        writes_before = mem.write_requests;
        test_op(0, MEM_BYTE, 0, 'h11F, 0, 'hFFFF_FF93, 0, 3);
        if (l2_hits != hits_before + 1 || mem.read_requests != reads_before ||
            mem.write_requests != writes_before)
            $fatal(1, "Expected an L2 hit with zero main-memory traffic");
        misses_before = l1_misses;
        test_op(0, MEM_WORD, 0, 'h11C, 0, 'h9372_A656);
        if (l1_misses != misses_before) $fatal(1, "Promoted line did not hit in L1");
        $display("Test 2 passed for the L2 hit bypass and L1 promotion");

        test_dependencies();
        $display("Test 3 passed for forwarding and memory dependencies");

        test_long_sequence();
        if (mem.request_stalls == 0 || mem.delayed_responses == 0 || misaligned || mem_error)
            $fatal(1, "Missing memory stalls or unexpected fault during long sequence");
        $display("Test 4 passed for 2048 accesses and 1024 readback checks");

        // Test 5. A cold load and a write-allocate store both fail at the first beat.
        mem.fail_next('h1800, 0);
        test_op(0, MEM_WORD, 0, 'h1800, 0, 0, 1, 3);
        if (!mem_error) $fatal(1, "Failed load did not set sticky memory error");
        mem.fail_next('h1800, 0);
        test_op(1, MEM_WORD, 0, 'h1800, 'h7639_8254, 0, 1);
        test_op(0, MEM_WORD, 0, 'h1800, 0, mem.initial_word('h1800/4));
        if (!mem_error) $fatal(1, "Memory error did not stay set");
        $display("Test 5 passed for faults, held results, and recovery");
        $display("TB_CACHE_HIERARCHY PASS");
        $finish;
    end

    initial begin
        #4000000;
        $fatal(1, "Cache hierarchy test timeout");
    end
endmodule
