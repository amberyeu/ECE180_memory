// bit 2: 0 = victim in ways 0/1, 1 = victim in ways 2/3
// bit 1: 0 = way 0, 1 = way 1      bit 0: 0 = way 2, 1 = way 3

module tb_l1_tree_plru;

    logic [2:0] plru_bits, updated_bits;
    logic [1:0] accessed_way, victim_way;
    int errors = 0;

    l1_tree_plru dut (
        .plru_bits    (plru_bits),
        .accessed_way (accessed_way),
        .updated_bits (updated_bits),
        .victim_way   (victim_way)
    );

    task automatic check(input logic [2:0] bits, input logic [1:0] way,
                         input logic [2:0] exp_bits, input logic [1:0] exp_victim);
        plru_bits    = bits;
        accessed_way = way;
        #1;
        if (updated_bits !== exp_bits || victim_way !== exp_victim) begin
            errors++;
            $display("FAIL: bits=%b way=%0d -> updated=%b (exp %b), victim=%0d (exp %0d)",
                     bits, way, updated_bits, exp_bits, victim_way, exp_victim);
        end
    endtask

    initial begin
        //     bits    way   updated  victim
        // Access each way starting from 000
        check(3'b000, 2'd0, 3'b110, 2'd0);
        check(3'b000, 2'd1, 3'b100, 2'd0);
        check(3'b000, 2'd2, 3'b001, 2'd0);
        check(3'b000, 2'd3, 3'b000, 2'd0);

        // Access each way starting from 111
        check(3'b111, 2'd0, 3'b111, 2'd3);
        check(3'b111, 2'd1, 3'b101, 2'd3);
        check(3'b111, 2'd2, 3'b011, 2'd3);
        check(3'b111, 2'd3, 3'b010, 2'd3);

        // Remaining states, every victim choice is tested
        check(3'b001, 2'd1, 3'b101, 2'd0);
        check(3'b010, 2'd0, 3'b110, 2'd1);
        check(3'b011, 2'd2, 3'b011, 2'd1);
        check(3'b100, 2'd2, 3'b001, 2'd2);
        check(3'b101, 2'd3, 3'b000, 2'd3);
        check(3'b110, 2'd1, 3'b100, 2'd2);

        if (errors == 0) $display("TB_L1_TREE_PLRU PASS");
        else             $display("TB_L1_TREE_PLRU FAIL: %0d errors", errors);
        $finish;
    end

endmodule
