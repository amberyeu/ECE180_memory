// Simple word memory for the LSU and cache tests.
module mem_model
    import mem_pkg::*;
#(
    parameter int WORDS = 16384,
    parameter int READY_PCT = 70,
    parameter int MAX_LATENCY = 3
) (
    input logic clk_i,
    input logic rst_ni,
    data_memory_if.server bus
);
    word_t words[WORDS];

    int read_requests, write_requests, request_stalls, delayed_responses;
    int ready_cycle, cycles_to_reply;
    int failures_left;
    bit fail_write;
    word_t fail_address;

    function automatic word_t initial_word(input int index);
        return 'hA5A5_0000 + word_t'(index);
    endfunction

    // Fail the next matching word request(s). Call this on a falling edge.
    task automatic fail_next(input word_t address, input bit store, input int count = 1);
        fail_address = address;
        fail_write = store;
        failures_left = count;
    endtask

    initial begin
        for (int i = 0; i < WORDS; i++) words[i] = initial_word(i);
    end

    // Accept requests in the first READY_PCT cycles of each 100-cycle window.
    assign bus.request_ready = rst_ni && !bus.response_valid && cycles_to_reply == 0 &&
                               ready_cycle < READY_PCT;

    always @(posedge clk_i) begin
        int index;
        bit failed;
        if (!rst_ni) begin
            read_requests <= 0;
            write_requests <= 0;
            request_stalls <= 0;
            delayed_responses <= 0;
            ready_cycle <= 0;
            cycles_to_reply <= 0;
            bus.response_valid <= 0;
            bus.read_data <= 0;
            bus.error <= 0;
            failures_left = 0;
        end else begin
            ready_cycle <= (ready_cycle + 1) % 100;
            if (bus.request_valid && !bus.request_ready) request_stalls <= request_stalls + 1;

            if (bus.request_valid && bus.request_ready) begin
                index = int'(bus.address / WORD_BYTES);
                if (bus.address % WORD_BYTES != 0 || index < 0 || index >= WORDS)
                    $fatal(1, "Invalid test memory address %h", bus.address);

                failed = failures_left > 0 && bus.address == fail_address && bus.write == fail_write;
                if (failed) failures_left--;
                bus.error <= failed;
                bus.read_data <= bus.write ? 0 : words[index];
                if (bus.write) begin
                    write_requests <= write_requests + 1;
                    if (!failed)
                        for (int b = 0; b < WORD_BYTES; b++)
                            if (bus.byte_enable[b]) words[index][8*b +: 8] <= bus.write_data[8*b +: 8];
                end else begin
                    read_requests <= read_requests + 1;
                end

                // Hold the response until ready. MAX_LATENCY controls the delay.
                cycles_to_reply <= MAX_LATENCY;
                bus.response_valid <= MAX_LATENCY == 0;
                if (MAX_LATENCY > 0) delayed_responses <= delayed_responses + 1;
            end else if (cycles_to_reply > 0) begin
                cycles_to_reply <= cycles_to_reply - 1;
                if (cycles_to_reply == 1) bus.response_valid <= 1;
            end else if (bus.response_valid && bus.response_ready) begin
                bus.response_valid <= 0;
            end
        end
    end
endmodule
