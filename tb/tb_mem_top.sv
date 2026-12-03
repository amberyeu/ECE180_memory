// Short, directed demo of the memory subsystem from the backend interface.
module tb_mem_top;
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
        .misaligned_o(misaligned), .mem_error_o(mem_error)
    );
    // A short ready window guarantees request stalls during an eight-word refill.
    mem_model #(.READY_PCT(30), .MAX_LATENCY(3)) mem (
        .clk_i(clk), .rst_ni(rst_n), .bus(mem_bus)
    );

    rob_tag_t next_tag = '0;
    int l1_misses = 0;
    int l2_hits = 0;

    always @(posedge clk) begin
        if (rst_n && dut.l2_req_valid && dut.l2_req_ready)
            l1_misses++;
        if (rst_n && dut.u_l2.promote_hit) begin
            l2_hits++;
            if (!dut.lsu_l1_if.response_valid || !dut.lsu_l1_if.response_ready ||
                dut.lsu_l1_if.error)
                $fatal(1, "L2 promoted a line without returning the word to the LSU on that edge");
        end
    end

    // Issue one word load or store and check the backend result.
    task automatic test_word(input bit store, input word_t addr, input word_t data,
                             input word_t expected, input int hold_cycles = 0,
                             input bit expect_fault = 0);
        renamed_uop_t uop;
        execution_result_t held_result;
        bit writeback;

        uop = '0;
        uop.decoded.mem_cmd = store ? MEM_STORE : MEM_LOAD;
        uop.decoded.mem_size = MEM_WORD;
        uop.rob_tag = next_tag;
        uop.has_destination = !store;
        uop.pdst = phys_reg_t'(1);
        next_tag = increment_rob_tag(next_tag, 2'd1);
        writeback = !store && !expect_fault;

        @(negedge clk);
        be.rob_head_tag = uop.rob_tag;
        be.issue_uop = uop;
        be.source_1 = addr;
        be.source_2 = data;
        be.issue_valid = 1;
        do @(posedge clk); while (!be.issue_ready);
        @(negedge clk);
        be.issue_valid = 0;

        do @(posedge clk); while (!be.result_valid);
        if (be.result.rob_tag !== uop.rob_tag || be.result.writeback_valid !== writeback ||
            be.result.value !== expected ||
            (writeback && be.result.writeback_pdst !== uop.pdst))
            $fatal(1, "Result for %h expected %h, got %h with writeback=%b",
                   addr, expected, be.result.value, be.result.writeback_valid);

        // Keep result_ready low and verify the full result stays stable.
        held_result = be.result;
        repeat (hold_cycles) begin
            @(posedge clk);
            if (!be.result_valid || be.result !== held_result)
                $fatal(1, "Result changed while the backend was stalled");
        end
        @(negedge clk);
        be.result_ready = 1;
        @(posedge clk);
        @(negedge clk);
        be.result_ready = 0;
    endtask

    initial begin
        int reads_before, writes_before, misses_before, hits_before, stalls_before;
        word_t addr, expected_word;

        be.issue_valid = 0;
        be.result_ready = 0;
        be.issue_uop = '0;
        be.source_1 = 0;
        be.source_2 = 0;
        be.rob_head_tag = '0;
        repeat (3) @(negedge clk);
        rst_n = 1;

        // 1. Load the last word of a cold line, then a different word in the same line.
        test_word(0, 'h11C, 0, 'hA5A5_0047);
        if (l1_misses != 1 || l2_hits != 0 || mem.read_requests != WORDS_PER_LINE)
            $fatal(1, "Expected a cold miss and one eight-word refill");
        test_word(0, 'h110, 0, 'hA5A5_0044);
        if (l1_misses != 1 || mem.read_requests != WORDS_PER_LINE || mem.write_requests != 0)
            $fatal(1, "Second load should hit in L1");
        $display("PASS 1/5 Cold miss fetched 8 words. A second word hit in L1.");

        // 2. Make line 0x100 dirty, then push it to L2 with four L1 conflicts.
        test_word(1, 'h11C, 'hCAFE_BABE, 0);
        for (int i = 1; i <= L1_WAYS; i++) begin
            addr = 'h11C + i*'h400;
            test_word(0, addr, 0, mem.initial_word(int'(addr/WORD_BYTES)));
        end
        hits_before = l2_hits;
        reads_before = mem.read_requests;
        writes_before = mem.write_requests;
        test_word(0, 'h11C, 0, 'hCAFE_BABE);
        if (l2_hits != hits_before + 1 || mem.read_requests != reads_before ||
            mem.write_requests != writes_before)
            $fatal(1, "Expected exactly one L2 hit and no main-memory traffic");
        misses_before = l1_misses;
        test_word(0, 'h11C, 0, 'hCAFE_BABE);
        if (l1_misses != misses_before) $fatal(1, "Promoted line did not hit in L1");
        $display("PASS 2/5 L2 sent CAFEBABE to the LSU on the promotion edge. No DRAM access.");

        // 3. These addresses share another L1 and L2 set. Eight dirty lines fit
        // across the two levels. The ninth evicts L2's LRU line, 0xC20.
        writes_before = mem.write_requests;
        for (int i = 0; i < L1_WAYS + L2_WAYS; i++)
            test_word(1, 'h020 + i*'h400, 'hDADA_0000 + i, 0);
        if (mem.write_requests != writes_before) $fatal(1, "Eviction occurred before both sets filled");
        test_word(1, 'h2020, 'hDADA_0008, 0);
        if (mem.write_requests != writes_before + WORDS_PER_LINE)
            $fatal(1, "Dirty eviction should write exactly one line");
        for (int i = 0; i < WORDS_PER_LINE; i++) begin
            expected_word = i == 0 ? 'hDADA_0003 : mem.initial_word('hC20/WORD_BYTES + i);
            if (mem.words['hC20/WORD_BYTES + i] !== expected_word)
                $fatal(1, "Wrong writeback data at word %0d of line 0xC20", i);
        end
        reads_before = mem.read_requests;
        test_word(0, 'hC20, 0, 'hDADA_0003);
        if (mem.read_requests != reads_before + WORDS_PER_LINE)
            $fatal(1, "Evicted line was not fetched from main memory");
        $display("PASS 3/5 Dirty victim 0xC20 wrote all 8 words. Reload returned DADA0003.");

        // 4. A cold refill sees memory wait states. The backend also holds the result.
        stalls_before = mem.request_stalls;
        test_word(0, 'h340, 0, 'hA5A5_00D0, 5);
        if (mem.request_stalls <= stalls_before) $fatal(1, "Expected main-memory request stalls");
        $display("PASS 4/5 Memory stalled %0d cycles. Backend result stayed stable for 5 cycles.",
                 mem.request_stalls - stalls_before);

        // 5. Fail the fourth word of a refill, then retry the original load.
        if (mem_error) $fatal(1, "Unexpected memory error before fault injection");
        reads_before = mem.read_requests;
        mem.fail_next('h56C, 0);
        test_word(0, 'h57C, 0, 0, 0, 1);
        if (!mem_error || mem.read_requests != reads_before + 4)
            $fatal(1, "Fault must set status and stop the refill at the failed beat");
        reads_before = mem.read_requests;
        test_word(0, 'h57C, 0, 'hA5A5_015F);
        if (!mem_error || mem.read_requests != reads_before + WORDS_PER_LINE)
            $fatal(1, "Retry must fetch a complete line and preserve the sticky error flag");
        if (misaligned) $fatal(1, "Unexpected misalignment");
        $display("PASS 5/5 Refill stopped at beat 4 with no load writeback. Retry fetched all 8 words.");

        $display("TB_MEM_TOP PASS");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Memory subsystem demo timeout");
    end
endmodule
