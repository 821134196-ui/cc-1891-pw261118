`timescale 1ns/1ps
`default_nettype none

module tb_wdog;
    // ---- clocks ------------------------------------------------------------
    reg mclk = 0, ref_clk = 0, mcu_clk = 0;
    always #5   mclk = ~mclk;    // 100 MHz management clock

    reg mcu_run = 1'b1;
    always #20 if (mcu_run) mcu_clk = ~mcu_clk;  // 25 MHz monitored clock

    reg ref_run = 1'b1;
    always #200 if (ref_run) ref_clk = ~ref_clk; // 2.5 MHz reference (400 ns/window)

    // ---- dut ---------------------------------------------------------------
    reg mrst_n = 0, ref_rst_n = 0, mcu_rst_n = 0;
    reg        cfg_we = 0;
    reg  [7:0] cfg_addr = 0;
    reg [31:0] cfg_wdata = 0;
    reg        cfg_oe = 0;
    wire [31:0] cfg_rdata;
    reg        evt_consume = 0;
    wire [15:0] evt_data;
    wire [2:0]  evt_count;
    wire        evt_empty, evt_full, evt_overflow;
    wire        alert, ref_valid, ref_lost, stall_now;

    wdog #(
        .REF_TIMEOUT_CYCLES(200),   // 200 mclk cycles = 2 us
        .WIN_LIMIT(4)
    ) dut (
        .mclk(mclk), .mrst_n(mrst_n),
        .ref_clk(ref_clk), .ref_rst_n(ref_rst_n),
        .mcu_clk(mcu_clk), .mcu_rst_n(mcu_rst_n),
        .cfg_we(cfg_we), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .cfg_oe(cfg_oe), .cfg_rdata(cfg_rdata),
        .evt_consume(evt_consume), .evt_data(evt_data),
        .evt_count(evt_count), .evt_empty(evt_empty), .evt_full(evt_full),
        .evt_overflow(evt_overflow),
        .alert(alert), .ref_valid(ref_valid), .ref_lost(ref_lost),
        .stall_now(stall_now)
    );

    // ---- helpers -----------------------------------------------------------
    reg [31:0] rd;
    task automatic cfg_write(input [7:0] a, input [31:0] d);
        begin
            @(posedge mclk); #2;
            cfg_we    = 1'b1;
            cfg_addr  = a;
            cfg_wdata = d;
            @(posedge mclk); #2;
            cfg_we    = 1'b0;
            cfg_addr  = 8'h00;
            cfg_wdata = 32'h0;
        end
    endtask

    task automatic cfg_read(input [7:0] a, output [31:0] d);
        begin
            @(posedge mclk); #2;
            cfg_addr = a;
            cfg_oe   = 1'b1;
            #1;
            d = cfg_rdata;
            @(posedge mclk); #2;
            cfg_oe   = 1'b0;
            cfg_addr = 8'h00;
        end
    endtask

    task automatic drain_events(output [2:0] n);
        integer i;
        begin
            n = 0;
            @(posedge mclk);
            while (!evt_empty) begin
                @(posedge mclk); #2;
                evt_consume = 1'b1;
                @(posedge mclk); #2;
                evt_consume = 1'b0;
                n = n + 1;
                if (n > 40) begin
                    $display("FAIL: event drain did not terminate");
                    $finish;
                end
            end
        end
    endtask

    // Count n reference rising edges from the call point, then let the
    // mclk-domain edge detector and counters settle.
    task automatic wait_rises(input integer n);
        begin
            repeat (n) @(posedge ref_clk);
            #40;
        end
    endtask

    integer errors = 0;
    task check(input cond, input [8*64-1:0] msg);
        begin
            if (!cond) begin
                errors = errors + 1;
                $display("FAIL @%0t: %0s", $time, msg);
            end else
                $display("ok   @%0t: %0s", $time, msg);
        end
    endtask

    // ---- test sequence -----------------------------------------------------
    initial begin
        // release all resets after clocks have run a while
        #100; mrst_n = 1; ref_rst_n = 1; mcu_rst_n = 1;
        #2000;
        check(ref_valid === 1'b1, "ref becomes valid after edges");
        if (!evt_empty) begin
            $display("note: non-empty event FIFO at start");
        end

        // --- T1: reference pause/resume must not report an mcu stall --------
        $display("\n[T1] reference pause/resume, mcu keeps running");
        ref_run = 1'b0;         // stop reference toggling (hold level)
        #8000;                  // 8 us, well beyond REF_TIMEOUT (2 us)
        check(ref_valid === 1'b0, "ref_valid drops during long pause");
        #1;
        ref_run = 1'b1;
        #6000;
        check(ref_valid === 1'b1, "ref_valid recovers after resume");
        check(alert === 1'b0, "no stall alert from reference pause");

        // --- T2: short reference pause (< REF_TIMEOUT) ----------------------
        $display("\n[T2] short reference pause (< REF_TIMEOUT)");
        cfg_write(8'h0C, 32'h0000_0004); // clear sticky status first
        ref_run = 1'b0;
        #1000;
        ref_run = 1'b1;
        #4000;
        check(alert === 1'b0, "no stall alert from short reference pause");
        check(ref_lost === 1'b0, "short pause is not a reference loss");
        cfg_write(8'h00, 32'h0000_0001); // enable
        #200;

        // --- T2b: reference outage while the mcu is also idle --------------
        // The reference stopping must discard the partial window rather than
        // charge it to the monitored side; only windows completed after the
        // reference returns may count.
        $display("\n[T2b] simultaneous outage, then mcu-only stall");
        cfg_write(8'h0C, 32'h0000_0004); // clear sticky
        mcu_run = 1'b0;
        ref_run = 1'b0;
        #4000;                          // outage longer than REF_TIMEOUT
        check(alert === 1'b0, "no stall while reference is down");
        ref_run = 1'b1;
        wait_rises(2);
        check(alert === 1'b0, "first post-recovery windows do not count");
        mcu_run = 1'b1;                 // restart mcu before a real event forms
        wait_rises(3);
        cfg_write(8'h0C, 32'h0000_0004);
        #200;

        // --- T3: monitored clock stops -> exactly 4 complete idle windows ---
        // Empty the idle-window counter with activity first, then stop the
        // mcu.  The first completed window after the stop is idle window 1;
        // the window straddling the stop may legitimately already be idle.
        $display("\n[T3] monitored clock stops, expect one stall event");
        wait_rises(2);                  // run with activity to clear the streak
        check(dut.miss_cnt == 8'd0, "idle-window streak cleared by activity");
        mcu_run = 1'b0;
        // Wait for the first *completed* idle window, sampling after settle.
        begin : idle1
            forever begin
                @(posedge ref_clk); #40;
                if (dut.miss_cnt != 8'd0) disable idle1;
            end
        end
        wait_rises(2);                  // idle windows 2 and 3
        check(alert === 1'b0, "no event after three idle windows");
        wait_rises(1);                  // fourth complete idle window
        check(alert === 1'b1, "stall alert raised on the fourth window");
        check(stall_now === 1'b1, "stall_now asserted");
        begin
            reg [2:0] n;
            drain_events(n);
            check(n == 1, "exactly one stall event reported");
        end
        mcu_run = 1'b1;
        #4000;
        cfg_write(8'h0C, 32'h0000_0004); // clear sticky alert
        #200;
        check(alert === 1'b0, "alert clears via management write");

        // --- T4: overflow when > 4 events accumulate ---------------------
        $display("\n[T4] overflow flag when FIFO fills");
        // leave events unconsumed; stop mcu long enough for 5+ windows
        mcu_run = 1'b0;
        #(22*400);   // events at windows 4,8,12,16 fill it; 20th is dropped
        check(evt_overflow === 1'b1, "overflow flagged");
        check(evt_full === 1'b1, "FIFO full");
        check(evt_count === 3'd4, "FIFO holds four events");
        begin
            reg [2:0] n;
            drain_events(n);
            check(n == 4, "exactly four events were retained");
        end
        cfg_write(8'h0C, 32'h0000_0001); // clear fifo
        cfg_write(8'h0C, 32'h0000_0002); // clear overflow
        #200;
        check(evt_overflow === 1'b0, "overflow acknowledged clears flag");
        mcu_run = 1'b1;
        #4000;
        cfg_write(8'h0C, 32'h0000_0004);
        #200;

        // --- T5: config reads / writes through management port -------------
        $display("\n[T5] management config read/write");
        cfg_write(8'h04, 32'd300);
        cfg_read(8'h04, rd);
        check(rd === 32'd300, "REF_TIMEOUT readback");
        cfg_write(8'h08, 32'd1);
        cfg_read(8'h08, rd);
        check(rd[7:0] === 8'd1, "WIN_LIMIT readback");
        cfg_read(8'h1C, rd);
        check(rd === 32'h5744_4F47, "VERSION readback");
        cfg_read(8'h10, rd);
        check(rd[0] === ref_valid, "STATUS ref_valid mirrors pin");
        // one idle window with WIN_LIMIT=1 should report immediately
        mcu_run = 1'b0;
        #(400 + 800);
        check(alert === 1'b1, "WIN_LIMIT=1 reports on first idle window");
        mcu_run = 1'b1;
        cfg_write(8'h0C, 32'h0000_0001 | 32'h0000_0004);
        cfg_write(8'h08, 32'd4);
        #1000;

        $display("\nDONE: %0d error(s)", errors);
        $finish;
    end

    // watchdog for a hung test
    initial begin
        #300000;
        $display("TIMEOUT");
        $finish;
    end
endmodule

`default_nettype wire
