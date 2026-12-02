// ranks: 0 = MRU, 3 = LRU. victim = first invalid way

module tb_l2_bip_lru;
    import mem_pkg::*;

    lru_ranks_t ranks_i, ranks_o;
    logic [3:0] valid_i;
    way_t       way_i, victim_o;
    logic       insert_mru_i;
    int errors = 0;

    l2_bip_lru dut (
        .ranks_i      (ranks_i),
        .valid_i      (valid_i),
        .way_i        (way_i),
        .insert_mru_i (insert_mru_i),
        .victim_o     (victim_o),
        .ranks_o      (ranks_o)
    );

    // build ranks in way order - r(rank of way 0, way 1, way 2, way 3)
    function automatic lru_ranks_t r(input int w0, input int w1, input int w2, input int w3);
        lru_ranks_t x;
        x[0] = w0; x[1] = w1; x[2] = w2; x[3] = w3;
        return x;
    endfunction

    task automatic check(input lru_ranks_t ranks, input logic [3:0] valid, input way_t way,
                         input logic mru, input way_t exp_victim, input lru_ranks_t exp_ranks);
        ranks_i      = ranks;
        valid_i      = valid;
        way_i        = way;
        insert_mru_i = mru;
        #1;
        if (victim_o !== exp_victim || ranks_o !== exp_ranks) begin
            errors++;
            $display("FAIL: way=%0d mru=%b valid=%b -> victim=%0d (exp %0d), ranks=%h (exp %h)",
                     way, mru, valid, victim_o, exp_victim, ranks_o, exp_ranks);
        end
    endtask

    initial begin
        //    ranks in       valid    way  mru  victim  ranks out
        // move to MRU (hit)
        check(r(0,1,2,3), 4'b1111, 2'd3, 1, 2'd3, r(1,2,3,0));
        check(r(0,1,2,3), 4'b1111, 2'd1, 1, 2'd3, r(1,0,2,3));
        check(r(0,1,2,3), 4'b1111, 2'd0, 1, 2'd3, r(0,1,2,3));  // already MRU
        check(r(3,2,1,0), 4'b1111, 2'd2, 1, 2'd0, r(3,2,0,1));

        // insert at LRU (BIP fill)
        check(r(0,1,2,3), 4'b1111, 2'd0, 0, 2'd3, r(3,0,1,2));
        check(r(0,1,2,3), 4'b1111, 2'd1, 0, 2'd3, r(0,3,1,2));
        check(r(0,1,2,3), 4'b1111, 2'd3, 0, 2'd3, r(0,1,2,3));  // already LRU
        check(r(2,0,3,1), 4'b1111, 2'd1, 0, 2'd2, r(1,3,2,0));

        // victim picks the first invalid way before the LRU way
        check(r(0,1,2,3), 4'b0000, 2'd0, 1, 2'd0, r(0,1,2,3));
        check(r(0,1,2,3), 4'b0101, 2'd0, 1, 2'd1, r(0,1,2,3));
        check(r(0,1,2,3), 4'b1011, 2'd0, 1, 2'd2, r(0,1,2,3));
        check(r(0,1,2,3), 4'b0111, 2'd0, 1, 2'd3, r(0,1,2,3));

        if (errors == 0) $display("TB_L2_BIP_LRU PASS");
        else             $display("TB_L2_BIP_LRU FAIL: %0d errors", errors);
        $finish;
    end

endmodule
