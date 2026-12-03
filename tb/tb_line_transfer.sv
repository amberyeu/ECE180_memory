module tb_line_transfer;
    import mem_pkg::*;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    logic start, write, busy, done, error;
    line_addr_t line;
    line_data_t wdata, rdata;
    data_memory_if bus();

    line_transfer dut (
        .clk_i(clk), .rst_ni(rst_n), .start_i(start), .write_i(write),
        .line_i(line), .wdata_i(wdata), .busy_o(busy), .done_o(done),
        .rdata_o(rdata), .error_o(error), .mem_if(bus)
    );

    localparam word_t BASE = 'h200;
    line_data_t memory_line;

    task automatic check_request(input int beat, input bit store, input word_t payload);
        if (!busy || !bus.request_valid || bus.address !== BASE + 4*beat || bus.write !== store)
            $fatal(1, "Wrong memory request for beat %0d at %h", beat, bus.address);
        if (store && (bus.byte_enable !== 4'b1111 || bus.write_data !== payload))
            $fatal(1, "Wrong write data or mask at beat %0d", beat);
    endtask

    task automatic test_line(input bit store, input line_data_t data,
                             input int bad_beat = -1, input bit start_while_busy = 0);
        int beats;
        beats = bad_beat < 0 ? WORDS_PER_LINE : bad_beat + 1;

        // Start a line transfer, then change the inputs to check they were saved.
        @(negedge clk);
        if (busy || done) $fatal(1, "Transfer was not idle");
        line = line_of(BASE);
        write = store;
        wdata = data;
        start = 1;

        @(negedge clk);
        if (!busy || done) $fatal(1, "Start did not make the transfer busy");
        line = '1;
        write = !store;
        wdata = ~data;
        start = start_while_busy;

        // Act as memory for each word. Keep ready low for two edges, accept
        // the request, then wait two more edges before sending the response.
        for (int i = 0; i < beats; i++) begin
            repeat (2) begin
                @(posedge clk);
                check_request(i, store, data[i]);
            end
            @(negedge clk);
            start = 0;
            bus.request_ready = 1;
            @(posedge clk);
            check_request(i, store, data[i]);

            @(negedge clk);
            bus.request_ready = 0;
            repeat (2) begin
                @(posedge clk);
                if (!busy || done || bus.request_valid || !bus.response_ready)
                    $fatal(1, "Transfer did not wait for response at beat %0d", i);
            end
            @(negedge clk);
            bus.read_data = memory_line[i];
            bus.error = i == bad_beat;
            bus.response_valid = 1;
            @(posedge clk);
            if (!bus.response_ready) $fatal(1, "Response was not accepted");
            @(negedge clk);
            bus.response_valid = 0;
            bus.error = 0;
            if (store && i != bad_beat) memory_line[i] = data[i];
        end

        if (!busy || !done || error !== (bad_beat >= 0))
            $fatal(1, "Wrong done or error after %0d beats", beats);
        if (!store && bad_beat < 0 && rdata !== memory_line)
            $fatal(1, "Expected line %h, got %h", memory_line, rdata);
        @(negedge clk);
        if (busy || done || bus.request_valid) $fatal(1, "Done must pulse for one cycle");
    endtask

    initial begin
        line_data_t original, written;
        start = 0;
        bus.request_ready = 0;
        bus.response_valid = 0;
        bus.error = 0;
        bus.read_data = 0;
        for (int i = 0; i < WORDS_PER_LINE; i++) begin
            original[i] = 'h1234_1000 + i;
            written[i] = 'h5678_2000 + i;
        end
        memory_line = original;
        repeat (3) @(negedge clk);
        rst_n = 1;

        // Test 1. Read, write, and reread the eight words at 0x200 through 0x21C.
        test_line(0, '0, -1, 1);
        test_line(1, written);
        test_line(0, '0);
        $display("Test 1 passed for ordered reads, writes, and stalls");

        // Test 2. Abort exactly on the failed word. Earlier writes took effect.
        test_line(0, '0, 0);
        test_line(0, '0, 7);
        test_line(1, original, 3);
        for (int i = 0; i < WORDS_PER_LINE; i++)
            if (memory_line[i] !== (i < 3 ? original[i] : written[i]))
                $fatal(1, "Unexpected word %0d after failed write", i);
        test_line(0, '0);
        $display("Test 2 passed for failed beats and successful restart");

        $display("TB_LINE_TRANSFER PASS");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Line transfer test timeout");
    end
endmodule
