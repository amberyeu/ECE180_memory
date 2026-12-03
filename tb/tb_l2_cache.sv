module tb_l2_cache;
    import mem_pkg::*;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    data_memory_if bus();
    logic req_valid, req_ready, resp_valid, resp_ready, mem_error, mem_fatal;
    l1_l2_req_t req;
    l2_l1_resp_t resp;
    l2_cache #(.MAX_WB_RETRIES(1)) dut (
        .clk_i(clk), .rst_ni(rst_n), .l1_req_valid_i(req_valid), .l1_req_ready_o(req_ready),
        .l1_req_i(req), .l1_resp_valid_o(resp_valid), .l1_resp_ready_i(resp_ready),
        .l1_resp_o(resp), .mem_if(bus), .mem_error_o(mem_error), .mem_fatal_o(mem_fatal)
    );
    mem_model mem (.clk_i(clk), .rst_ni(rst_n), .bus(bus));

    localparam word_t COLD = 'h9000;
    localparam word_t NO_VICTIM = '1;
    line_data_t cold_data;

    function automatic line_data_t pattern(input word_t addr);
        line_data_t data;
        for (int i = 0; i < WORDS_PER_LINE; i++) data[i] = 'h9136_0000 + addr + i;
        return data;
    endfunction

    function automatic int find_line(input word_t addr);
        line_addr_t line;
        l2_index_t set_index;
        line = line_of(addr);
        set_index = l2_index(line);
        for (int w = 0; w < L2_WAYS; w++)
            if (dut.valid_q[set_index][w] && dut.tag_q[set_index][w] == l2_tag(line)) return w;
        return -1;
    endfunction

    task automatic reset_l2();
        @(negedge clk);
        rst_n = 0;
        req_valid = 0;
        resp_ready = 0;
        req = '0;
        repeat (3) @(negedge clk);
        rst_n = 1;
    endtask

    // Act as L1 and offer a line to fetch, with an optional evicted line.
    task automatic request(input word_t addr, input word_t victim = NO_VICTIM, input bit dirty = 0);
        @(negedge clk);
        req.fetch_line = line_of(addr);
        req.victim_valid = victim != NO_VICTIM;
        req.victim_dirty = dirty;
        req.victim_line = line_of(victim);
        req.victim_data = pattern(victim);
        req_valid = 1;
        do @(posedge clk); while (!req_ready);
        @(negedge clk);
        req_valid = 0;
        req = '0;
    endtask

    task automatic check_response(input line_data_t data, input bit dirty = 0,
                                  input bit error = 0, input bit hit = 0, input int stall = 0);
        l2_l1_resp_t held;
        resp_ready = stall == 0;
        @(posedge clk);
        if (hit && !resp_valid) $fatal(1, "L2 hit did not respond in the lookup cycle");
        while (!resp_valid) @(posedge clk);
        if (resp.error !== error || (!error && (resp.data !== data || resp.dirty !== dirty)))
            $fatal(1, "L2 response mismatch, got data %h dirty %b error %b",
                   resp.data, resp.dirty, resp.error);

        held = resp;
        if (stall > 0) begin
            repeat (stall) begin
                @(posedge clk);
                if (!resp_valid || resp !== held || req_ready) $fatal(1, "Stalled L2 response changed");
            end
            @(negedge clk);
            resp_ready = 1;
            @(posedge clk);
        end
        @(negedge clk);
        resp_ready = 0;
        if (resp_valid) $fatal(1, "Duplicate L2 response");
    endtask

    task automatic cold_miss(input word_t victim, input bit dirty = 0);
        request(COLD, victim, dirty);
        check_response(cold_data);
    endtask

    initial begin
        int reads_before, writes_before, victim_way;
        word_t addr;
        for (int i = 0; i < WORDS_PER_LINE; i++) cold_data[i] = mem.initial_word(COLD/4 + i);
        reset_l2();

        // Test 1. A stride of 0x400 keeps the L2 set the same. Fill all ways.
        for (int way = 0; way < L2_WAYS; way++) begin
            cold_miss(way*'h400, 1);
            if (find_line(way*'h400) != way) $fatal(1, "Expected invalid way %0d to be filled", way);
        end
        if (find_line(COLD) >= 0 || mem.read_requests != 32 || mem.write_requests != 0)
            $fatal(1, "Expected four refills to pass through L2 into L1");

        // Hit way 1 and demote another line to the same set. It reuses way 1.
        request('h400, 'h1000, 1);
        check_response(pattern('h400), 1, 0, 1, 3);
        if (find_line('h400) >= 0 || find_line('h1000) != 1 ||
            mem.read_requests != 32 || mem.write_requests != 0)
            $fatal(1, "Same-set swap used the wrong way or touched memory");
        $display("Test 1 passed for cold misses, invalid ways, and same-set swap");

        // Test 2. Line 0x1000 is now LRU. Send a new victim for its full set.
        cold_miss('h100, 1); // Another set, used for the cross-set hit below.
        reads_before = mem.read_requests;
        mem.fail_next(COLD + 12, 0);
        request(COLD, 'h1400, 1);
        check_response('0, 0, 1);
        if (!mem_error || find_line('h1400) >= 0 || find_line('h1000) < 0 ||
            mem.read_requests != reads_before + 4 || mem.write_requests != 0)
            $fatal(1, "Failed refill changed the victim set or used extra requests");

        reads_before = mem.read_requests;
        mem.fail_next('h1008, 1);
        request(COLD, 'h1400, 1);
        check_response(cold_data);
        if (find_line('h1400) < 0 || find_line('h1000) >= 0 || mem_fatal ||
            mem.read_requests != reads_before + 8 || mem.write_requests != 3 + 8)
            $fatal(1, "Miss writeback should recover on the last allowed retry");
        request('h1000);
        check_response(pattern('h1000));

        // Test 3. Return the hit from another set before writing back 0x1400.
        reads_before = mem.read_requests;
        writes_before = mem.write_requests;
        mem.fail_next('h1404, 1);
        request('h100, 'h1800, 1);
        check_response(pattern('h100), 1, 0, 1);
        if (mem.read_requests != reads_before || mem.write_requests != writes_before ||
            req_ready || find_line('h100) >= 0 || find_line('h1800) >= 0 || find_line('h1400) < 0)
            $fatal(1, "Cross-set response did not precede background writeback");

        while (!req_ready) @(negedge clk);
        if (mem.write_requests != writes_before + 2 + 8 || !mem_error || mem_fatal ||
            find_line('h1800) < 0 || find_line('h1400) >= 0)
            $fatal(1, "Writeback did not retry and complete");
        request('h1400);
        check_response(pattern('h1400)); // Read all eight written-back words from memory.
        $display("Tests 2 and 3 passed for refill errors, early response and dirty writeback retry");

        // Test 4. An early hit can complete even if its background writeback goes fatal.
        cold_miss('h200, 1);
        writes_before = mem.write_requests;
        mem.fail_next('h1804, 1, 2);
        request('h200, 'h1C00, 1);
        check_response(pattern('h200), 1, 0, 1);
        while (!mem_fatal) @(negedge clk);
        victim_way = find_line('h1800);
        if (victim_way < 0 || find_line('h1C00) >= 0 ||
            dut.data_q[0][victim_way] !== pattern('h1800) ||
            dut.req_q.victim_data !== pattern('h1C00))
            $fatal(1, "Fatal writeback must retain both dirty lines");
        repeat (10) begin
            @(negedge clk);
            if (!mem_fatal || req_ready || bus.request_valid || mem.write_requests != writes_before + 4)
                $fatal(1, "Fatal state must stop further requests and retries");
        end
        $display("Test 4 passed for bounded background retries and dirty data retention");

        // Test 5. BIP inserts at LRU except on the 32nd insertion, which is MRU.
        reset_l2();
        if (mem_fatal) $fatal(1, "Reset did not clear fatal status");
        for (int i = 1; i <= 33; i++) begin
            addr = 'h40 + i*'h400;
            cold_miss(addr);
            victim_way = find_line(addr);
            if (victim_way < 0) $fatal(1, "Insertion %0d is missing", i);
            if (dut.rank_q[2][victim_way] !== (i == 32 ? 2'd0 : 2'd3))
                $fatal(1, "Wrong BIP rank at insertion %0d", i);
        end
        if (mem.write_requests != 0 || mem_error ||
            find_line('h8040) < 0 || find_line('h7C40) >= 0)
            $fatal(1, "Clean eviction or MRU retention did not match BIP");
        $display("Test 5 passed for BIP and clean eviction");

        $display("TB_L2_CACHE PASS");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "L2 cache test timeout");
    end
endmodule
