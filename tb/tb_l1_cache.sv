module tb_l1_cache;
    import mem_pkg::*;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    data_memory_if cpu();
    logic req_valid, req_ready, resp_valid, resp_ready;
    l1_l2_req_t req;
    l2_l1_resp_t resp;

    l1_cache dut (
        .clk_i(clk), .rst_ni(rst_n), .lsu_if(cpu),
        .l2_req_valid_o(req_valid), .l2_req_ready_i(req_ready), .l2_req_o(req),
        .l2_resp_valid_i(resp_valid), .l2_resp_ready_o(resp_ready), .l2_resp_i(resp)
    );

    localparam word_t NO_VICTIM = '1;

    task automatic request(input word_t addr, input bit store = 0, input word_t data = 0,
                           input byte_en_t mask = 0, input bit stall_response = 0);
        @(negedge clk);
        cpu.address = addr;
        cpu.write = store;
        cpu.write_data = data;
        cpu.byte_enable = mask;
        cpu.response_ready = !stall_response;
        cpu.request_valid = 1;
        do @(posedge clk); while (!cpu.request_ready);
        @(negedge clk);
        cpu.request_valid = 0;
    endtask

    task automatic check_word(input word_t expected, input bit error = 0);
        if (!cpu.response_valid || cpu.read_data !== expected || cpu.error !== error)
            $fatal(1, "Response at %h expected data %h error %b, got %h error %b valid %b",
                   cpu.address, expected, error, cpu.read_data, cpu.error, cpu.response_valid);
    endtask

    task automatic check_hit(input word_t expected);
        do begin
            @(posedge clk);
            if (req_valid) $fatal(1, "L1 hit at %h sent a request to L2", cpu.address);
        end while (!cpu.response_valid);
        check_word(expected);
        @(negedge clk);
    endtask

    // Act as L2. Accept the fetch and its victim, then supply the refill line.
    task automatic refill(input line_data_t data, input word_t expected,
                          input bit dirty = 0, input bit error = 0,
                          input word_t victim_addr = NO_VICTIM, input line_data_t victim_data = '0);
        l1_l2_req_t held;

        do @(posedge clk); while (!req_valid);
        if (req.fetch_line !== line_of(cpu.address) || req.victim_valid !== (victim_addr != NO_VICTIM))
            $fatal(1, "Wrong fetch address or victim valid bit at %h", cpu.address);
        if (victim_addr != NO_VICTIM &&
            (req.victim_line !== line_of(victim_addr) || !req.victim_dirty || req.victim_data !== victim_data))
            $fatal(1, "Wrong dirty victim for miss at %h, expected %h", cpu.address, victim_addr);

        held = req;
        repeat (2) begin
            @(posedge clk);
            if (!req_valid || req !== held) $fatal(1, "Stalled L2 request changed");
        end
        @(negedge clk);
        req_ready = 1;
        @(posedge clk);
        @(negedge clk);
        req_ready = 0;
        repeat (2) begin
            @(posedge clk);
            if (cpu.response_valid || cpu.request_ready || req_valid)
                $fatal(1, "L1 advanced before the L2 reply");
        end

        @(negedge clk);
        resp.data = data;
        resp.dirty = dirty;
        resp.error = error;
        resp_valid = 1;
        @(posedge clk);
        if (!resp_ready) $fatal(1, "L1 did not accept the refill");
        check_word(expected, error); // check on the refill edge, before reading L1 again
        @(negedge clk);
        resp_valid = 0;
        resp = '0;

        if (!cpu.response_ready) begin
            repeat (3) begin
                @(posedge clk);
                check_word(expected, error);
                if (cpu.request_ready) $fatal(1, "New request accepted with a stalled response");
            end
            @(negedge clk);
            cpu.response_ready = 1;
            @(posedge clk);
            @(negedge clk);
        end
        if (cpu.response_valid) $fatal(1, "Duplicate L1 response");
    endtask

    initial begin
        line_data_t a, b, c, d, e;
        for (int i = 0; i < WORDS_PER_LINE; i++) begin
            a[i] = 'h1000 + i;
            b[i] = 'h2000 + i;
            c[i] = 'h3000 + i;
            d[i] = 'h4000 + i;
            e[i] = 'h5000 + i;
        end
        a[7] = 'h1122_3344;
        c[0] = 'h1122_3344;
        cpu.request_valid = 0;
        cpu.response_ready = 0;
        req_ready = 0;
        resp_valid = 0;
        resp = '0;
        repeat (3) @(negedge clk);
        rst_n = 1;

        // Test 1. Fill at word 7, then change two byte lanes on a store hit.
        request('h01C, 0, 0, 0, 1);
        refill(a, 'h1122_3344);
        if (dut.plru_q[0] !== 3'b110) $fatal(1, "Wrong PLRU after way 0 fill");
        request('h01C, 1, 'hDEAD_BEEF, 4'b0101);
        check_hit(0);
        a[7] = 'h11AD_33EF;
        request('h01C);
        check_hit('h11AD_33EF);
        request('h004);
        check_hit('h1001);
        $display("Test 1 passed for refill forwarding, stalls and masked store hit");

        // Test 2. A stride of 0x100 keeps the L1 set index at zero.
        request('h100);
        refill(b, 'h2000, 1);
        if (dut.plru_q[0] !== 3'b100 || dut.dirty_q[0][1] !== 1'b1)
            $fatal(1, "Wrong PLRU or inherited dirty bit after way 1 fill");
        request('h200, 1, 'hA1B2_C3D4, 4'b1010);
        refill(c, 0);
        c[0] = 'hA122_C344;
        if (dut.plru_q[0] !== 3'b001) $fatal(1, "Wrong PLRU after way 2 store fill");
        request('h300);
        refill(d, 'h4000);
        if (dut.plru_q[0] !== 3'b000) $fatal(1, "Wrong PLRU after way 3 fill");

        // Test 3. Failed refill leaves line A available. Hitting A then
        // changes the PLRU choice, so a successful retry evicts line C.
        request('h400, 0, 0, 0, 1);
        refill('1, 0, 0, 1, 'h000, a);
        if (dut.plru_q[0] !== 3'b000) $fatal(1, "Failed refill changed PLRU");
        request('h01C);
        check_hit('h11AD_33EF);
        request('h400);
        refill(e, 'h5000, 0, 0, 'h200, c);
        request('h41C);
        check_hit('h5007);
        $display("Tests 2 and 3 passed for invalid ways, PLRU, dirty victims and refill errors");

        $display("TB_L1_CACHE PASS");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "L1 cache test timeout");
    end
endmodule
