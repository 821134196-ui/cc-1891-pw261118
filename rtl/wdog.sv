// -----------------------------------------------------------------------------
// wdog -- cross-clock watchdog / activity monitor
//
//  * ref_clk   : reference clock.  Its edges define complete reference windows.
//  * mcu_clk   : monitored clock.
//  * mclk      : free-running management clock.  All config and reports live
//                here and are synchronous to it.
//
//  Behaviour: while the reference is valid, the monitored side must show at
//  least one edge in every complete reference window.  WIN_LIMIT consecutive
//  complete windows without an mcu edge raise one stall event.  While the
//  outage lasts, another event is raised every WIN_LIMIT idle windows.  A
//  reference pause/resume never creates an mcu-stall event: a window only
//  completes on a reference edge, and a reference timeout discards the
//  partial window.
//
//  Reports: 4-entry, non-stalling event FIFO (16-bit events:
//  {2-bit reason, 14-bit payload}).  A push into a full FIFO is dropped and
//  the sticky evt_overflow flag is set.
//
//  Reset style: asynchronous assert, synchronous release, separately per clock
//  domain.  ref_clk / mcu_clk edges are detected by toggle flops in their own
//  domain, then synchronized into mclk.  Clocks slower than half the mclk rate
//  are handled exactly; a source clock running faster than mclk/2 cannot be
//  counted edge-for-edge by sampling (aliasing), so REF_TIMEOUT and window
//  sizing assume ref_clk/mcu_clk are the slow clocks and mclk samples them.
//
//  Config / status map (mclk domain, 8-bit address, cfg_oe qualifies reads):
//    0x00 CONTROL      R/W [0] monitor enable (reset 1)
//                          [4] report reference-loss events (reset 0)
//                      R: {27'b0, report_ref_lost, 3'b0, mon_en}
//    0x04 REF_TIMEOUT  R/W reference timeout in mclk cycles (reset param)
//    0x08 WIN_LIMIT    R/W consecutive idle windows before an event (reset 4)
//    0x0C CLEAR        W   one-shot actions (write-data bits, no stored state)
//                          [0] clear event FIFO
//                          [1] clear evt_overflow
//                          [2] clear alert / ref_lost sticky
//    0x10 STATUS       R   [0] ref_valid
//                          [1] ref_lost (sticky)
//                          [2] alert (sticky)
//                          [3] evt_overflow
//                          [7:4] event FIFO level
//                          [15:8] idle-window counter
//                          [16] stall_now
//                          [17] monitor enable
//                          [18] report_ref_lost
//                          [19] mcu reset released (synchronized)
//    0x14 EVENT_DATA   R   head event
//                          reason 0: monitored stall, payload = last window
//                                    length in mclk cycles
//                          reason 1: reference loss, payload = 0
//    0x18 EVENT_POP    W   write bit 0 to pop the head event
//    0x1C VERSION      R
//    0x20 LAST_WINDOW  R   mclk cycles of the most recent completed window
// -----------------------------------------------------------------------------
`default_nettype none
`timescale 1ns/1ps

module wdog #(
    parameter integer REF_TIMEOUT_CYCLES = 4096,
    parameter integer WIN_LIMIT          = 4,
    parameter [31:0]  VERSION            = 32'h5744_4F47 // "WDOG"
) (
    input  wire        mclk,          // free-running management clock
    input  wire        mrst_n,        // async assert / sync release
    input  wire        ref_clk,       // reference clock
    input  wire        ref_rst_n,
    input  wire        mcu_clk,       // monitored clock
    input  wire        mcu_rst_n,

    // management configuration port (mclk domain)
    input  wire        cfg_we,
    input  wire [7:0]  cfg_addr,
    input  wire [31:0] cfg_wdata,
    input  wire        cfg_oe,
    output reg  [31:0] cfg_rdata,

    // management report port (mclk domain)
    input  wire        evt_consume,   // pop head event
    output wire [15:0] evt_data,
    output wire [2:0]  evt_count,
    output wire        evt_empty,
    output wire        evt_full,
    output wire        evt_overflow,

    output reg         alert,         // sticky monitored-stall alarm
    output wire        ref_valid,
    output wire        ref_lost,      // sticky reference-loss status
    output wire        stall_now
);

    localparam integer WIN_W = 14;                       // window length counter
    localparam [WIN_W-1:0] WIN_MAX = {WIN_W{1'b1}};

    // -------------------------------------------------------------------------
    // Reset synchronizers: async assert, synchronous release.
    // -------------------------------------------------------------------------
    reg [1:0] mrst_sync = 2'b00;
    always @(posedge mclk or negedge mrst_n) begin
        if (!mrst_n) mrst_sync <= 2'b00;
        else         mrst_sync <= {mrst_sync[0], 1'b1};
    end
    wire rst_n = mrst_sync[1];

    reg [1:0] ref_rst_sync = 2'b00;
    always @(posedge ref_clk or negedge ref_rst_n) begin
        if (!ref_rst_n) ref_rst_sync <= 2'b00;
        else            ref_rst_sync <= {ref_rst_sync[0], 1'b1};
    end
    wire ref_rst_n_s = ref_rst_sync[1];

    reg [1:0] mcu_rst_sync = 2'b00;
    always @(posedge mcu_clk or negedge mcu_rst_n) begin
        if (!mcu_rst_n) mcu_rst_sync <= 2'b00;
        else            mcu_rst_sync <= {mcu_rst_sync[0], 1'b1};
    end
    wire mcu_rst_n_s = mcu_rst_sync[1];

    // -------------------------------------------------------------------------
    // Edge visibility: each source rising edge flips a toggle in its own
    // domain.  A change of the synchronized toggle is one observed edge.
    // -------------------------------------------------------------------------
    reg ref_tog;
    always @(posedge ref_clk or negedge ref_rst_n_s) begin
        if (!ref_rst_n_s) ref_tog <= 1'b0;
        else              ref_tog <= ~ref_tog;
    end

    reg mcu_tog;
    always @(posedge mcu_clk or negedge mcu_rst_n_s) begin
        if (!mcu_rst_n_s) mcu_tog <= 1'b0;
        else              mcu_tog <= ~mcu_tog;
    end

    reg ref_tog_s1, ref_tog_s2, ref_tog_s2_q;
    reg mcu_tog_s1, mcu_tog_s2, mcu_tog_s2_q;
    reg ref_rst_ms1, ref_rst_ms2;
    reg mcu_rst_ms1, mcu_rst_ms2;

    always @(posedge mclk or negedge rst_n) begin
        if (!rst_n) begin
            ref_tog_s1   <= 1'b0;
            ref_tog_s2   <= 1'b0;
            ref_tog_s2_q <= 1'b0;
            mcu_tog_s1   <= 1'b0;
            mcu_tog_s2   <= 1'b0;
            mcu_tog_s2_q <= 1'b0;
            ref_rst_ms1  <= 1'b0;
            ref_rst_ms2  <= 1'b0;
            mcu_rst_ms1  <= 1'b0;
            mcu_rst_ms2  <= 1'b0;
        end else begin
            ref_tog_s1   <= ref_tog;
            ref_tog_s2   <= ref_tog_s1;
            ref_tog_s2_q <= ref_tog_s2;
            mcu_tog_s1   <= mcu_tog;
            mcu_tog_s2   <= mcu_tog_s1;
            mcu_tog_s2_q <= mcu_tog_s2;
            ref_rst_ms1  <= ref_rst_n;
            ref_rst_ms2  <= ref_rst_ms1;
            mcu_rst_ms1  <= mcu_rst_n;
            mcu_rst_ms2  <= mcu_rst_ms1;
        end
    end

    wire ref_edge = ref_tog_s2 ^ ref_tog_s2_q;
    wire mcu_edge = mcu_tog_s2 ^ mcu_tog_s2_q;
    wire ref_ok   = ref_rst_ms2;
    wire mcu_ok   = mcu_rst_ms2;

    // Any mcu edge, or the monitored domain held in reset, counts as activity.
    wire mcu_activity = mcu_edge || !mcu_ok;

    // -------------------------------------------------------------------------
    // Reference / window state machine and event detection
    // -------------------------------------------------------------------------
    reg        ref_valid_r;
    reg [31:0] ref_to_cnt;
    reg        ref_lost_sticky;
    reg        win_active;
    reg        win_mcu_seen;
    reg [WIN_W-1:0] win_cyc;
    reg [WIN_W-1:0] last_win_cyc;
    reg [7:0]  miss_cnt;
    reg        stall_pulse;
    reg [WIN_W-1:0] stall_payload;
    reg        reflost_pulse;

    reg        mon_en;
    reg        report_ref_lost;
    reg [31:0] cfg_ref_to;
    reg [7:0]  cfg_win_kill;

    // A reference timeout discards the partial window: the reference stopping
    // must never be attributed to the monitored side.
    wire ref_timeout = ref_valid_r && (ref_to_cnt <= 32'd1) && !ref_edge;

    always @(posedge mclk or negedge rst_n) begin
        if (!rst_n) begin
            ref_valid_r     <= 1'b0;
            ref_to_cnt      <= (REF_TIMEOUT_CYCLES < 1) ? 32'd1
                                                       : REF_TIMEOUT_CYCLES;
            ref_lost_sticky <= 1'b0;
            win_active      <= 1'b0;
            win_mcu_seen    <= 1'b0;
            win_cyc         <= {WIN_W{1'b0}};
            last_win_cyc    <= {WIN_W{1'b0}};
            miss_cnt        <= 8'd0;
            alert           <= 1'b0;
            stall_pulse     <= 1'b0;
            stall_payload   <= {WIN_W{1'b0}};
            reflost_pulse   <= 1'b0;
        end else begin
            stall_pulse   <= 1'b0;
            reflost_pulse <= 1'b0;

            if (win_active && (win_cyc != WIN_MAX))
                win_cyc <= win_cyc + 1'b1;

            if (!ref_ok) begin
                // Reference held in reset: no trusted window may exist.
                ref_valid_r  <= 1'b0;
                win_active   <= 1'b0;
                win_mcu_seen <= 1'b0;
                miss_cnt     <= 8'd0;
                ref_to_cnt   <= cfg_ref_to;
            end else if (ref_edge) begin
                // Every reference edge reloads the loss timer.
                ref_to_cnt <= cfg_ref_to;

                if (!ref_valid_r) begin
                    // First edge, or the recovery edge after a reference
                    // outage: open a fresh window, discard the interval
                    // before it (a reference pause is not an mcu stall).
                    ref_valid_r  <= 1'b1;
                    win_active   <= 1'b1;
                    win_mcu_seen <= mcu_activity;
                    win_cyc      <= {WIN_W{1'b0}};
                    miss_cnt     <= 8'd0;
                end else begin
                    // Evaluate the window that just completed.
                    if (win_active) begin
                        last_win_cyc <= win_cyc;
                        if (win_mcu_seen || mcu_activity || !mcu_ok) begin
                            // Activity present: clear the idle-window streak.
                            miss_cnt <= 8'd0;
                        end else if (mon_en) begin
                            if ((cfg_win_kill != 8'd0) &&
                                (miss_cnt >= (cfg_win_kill - 8'd1))) begin
                                // Nth consecutive idle window: report.  The
                                // streak restarts, so a long outage reports
                                // again every N windows until activity returns
                                // (events can therefore fill the FIFO).
                                stall_pulse   <= 1'b1;
                                stall_payload <= win_cyc;
                                alert         <= 1'b1;
                                miss_cnt      <= 8'd0;
                            end else begin
                                miss_cnt <= miss_cnt + 8'd1;
                            end
                        end else begin
                            miss_cnt <= 8'd0;
                        end
                    end
                    // Open the next window.
                    win_active   <= 1'b1;
                    win_mcu_seen <= mcu_activity;
                    win_cyc      <= {WIN_W{1'b0}};
                end
            end else if (ref_timeout) begin
                // Reference stopped: throw the partial window away.  Do not
                // touch miss_cnt beyond clearing it: this is not mcu activity
                // and it must not accumulate toward a stall event.
                ref_valid_r     <= 1'b0;
                win_active      <= 1'b0;
                win_mcu_seen    <= 1'b0;
                miss_cnt        <= 8'd0;
                ref_to_cnt      <= cfg_ref_to;
                ref_lost_sticky <= 1'b1;
                if (report_ref_lost)
                    reflost_pulse <= 1'b1;
            end else begin
                if (ref_valid_r && win_active) begin
                    if (mcu_activity)
                        win_mcu_seen <= 1'b1;
                    if (!mon_en)
                        miss_cnt <= 8'd0;
                end
                if (ref_valid_r) begin
                    if (ref_to_cnt > 32'd1)
                        ref_to_cnt <= ref_to_cnt - 32'd1;
                end else begin
                    ref_to_cnt <= cfg_ref_to;
                end
            end

            // Clearing is the last assignment: acknowledge always wins.
            if (clr_sticky) begin
                ref_lost_sticky <= 1'b0;
                alert           <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Configuration registers, event FIFO and report bookkeeping
    // -------------------------------------------------------------------------
    reg [15:0] evt_mem [0:3];
    reg [1:0]  wptr, rptr;
    reg [2:0]  fifo_level;
    reg        ovf_r;

    wire wr_ctrl    = cfg_we && (cfg_addr == 8'h00);
    wire wr_to      = cfg_we && (cfg_addr == 8'h04);
    wire wr_limit   = cfg_we && (cfg_addr == 8'h08);
    wire wr_clear   = cfg_we && (cfg_addr == 8'h0C);
    wire wr_pop     = cfg_we && (cfg_addr == 8'h18) && cfg_wdata[0];
    // CLEAR register: one-shot actions, never any stored state.
    wire clr_fifo   = wr_clear && cfg_wdata[0];
    wire clr_ovf    = wr_clear && cfg_wdata[1];
    wire clr_sticky = wr_clear && cfg_wdata[2];
    wire pop_req    = evt_consume || wr_pop;

    wire        evt_empty_w = (fifo_level == 3'd0);
    wire        do_pop      = pop_req && !evt_empty_w;
    wire        push_ok     = stall_pulse || reflost_pulse;
    wire [15:0] push_data   = stall_pulse ? {2'b00, stall_payload}
                                          : {2'b01, {WIN_W{1'b0}}};
    // A push may use the slot freed by a simultaneous pop.
    wire        push_room   = (fifo_level < 3'd4) || do_pop;
    wire        push_accept = push_ok && push_room;
    wire        push_drop   = push_ok && !push_room;

    always @(posedge mclk or negedge rst_n) begin
        if (!rst_n) begin
            mon_en          <= 1'b1;
            report_ref_lost <= 1'b0;
            cfg_ref_to      <= (REF_TIMEOUT_CYCLES < 1) ? 32'd1
                                                        : REF_TIMEOUT_CYCLES;
            cfg_win_kill    <= (WIN_LIMIT < 1) ? 8'd1 : WIN_LIMIT[7:0];
            wptr            <= 2'd0;
            rptr            <= 2'd0;
            fifo_level      <= 3'd0;
            ovf_r           <= 1'b0;
        end else begin
            // Configuration writes (values are sanitized, never zero).
            if (wr_ctrl) begin
                mon_en          <= cfg_wdata[0];
                report_ref_lost <= cfg_wdata[4];
            end
            if (wr_to)
                cfg_ref_to <= (cfg_wdata == 32'd0) ? 32'd1 : cfg_wdata;
            if (wr_limit)
                cfg_win_kill <= (cfg_wdata[7:0] == 8'd0) ? 8'd1
                                                         : cfg_wdata[7:0];

            if (clr_fifo) begin
                // Emptying the FIFO discards its contents; overflow history is
                // cleared only by its own acknowledge bit.
                wptr       <= 2'd0;
                rptr       <= 2'd0;
                fifo_level <= 3'd0;
            end else begin
                if (do_pop)
                    rptr <= rptr + 2'd1;
                if (push_accept) begin
                    evt_mem[wptr] <= push_data;
                    wptr          <= wptr + 2'd1;
                end
                if (push_drop)
                    ovf_r <= 1'b1;
                else if (clr_ovf)
                    ovf_r <= 1'b0;

                case ({push_accept, do_pop})
                    2'b10:   fifo_level <= fifo_level + 3'd1;
                    2'b01:   fifo_level <= fifo_level - 3'd1;
                    default: fifo_level <= fifo_level;
                endcase
            end
        end
    end

    assign evt_empty    = evt_empty_w;
    assign evt_full     = (fifo_level == 3'd4);
    assign evt_count    = fifo_level;
    assign evt_overflow = ovf_r;
    assign evt_data     = evt_empty_w ? 16'h0000 : evt_mem[rptr];

    // -------------------------------------------------------------------------
    // Status outputs
    // -------------------------------------------------------------------------
    assign ref_valid = ref_valid_r;
    assign ref_lost  = ref_lost_sticky;
    assign stall_now = alert && mon_en && ref_valid_r;

    // -------------------------------------------------------------------------
    // Configuration read mux (fully defaulted -> no latch)
    // -------------------------------------------------------------------------
    always @(*) begin
        cfg_rdata = 32'h0000_0000;
        if (cfg_oe) begin
            case (cfg_addr)
                8'h00: cfg_rdata = {27'h0, report_ref_lost, 3'h0, mon_en};
                8'h04: cfg_rdata = cfg_ref_to;
                8'h08: cfg_rdata = {24'h0, cfg_win_kill};
                // 0x10 STATUS
                8'h10: cfg_rdata = {12'h0, mcu_ok, report_ref_lost, mon_en,
                                    stall_now, miss_cnt, {1'b0, fifo_level},
                                    ovf_r, alert, ref_lost_sticky, ref_valid_r};
                8'h14: cfg_rdata = {16'h0, evt_data};
                8'h1C: cfg_rdata = VERSION;
                8'h20: cfg_rdata = {18'h0, last_win_cyc};
                default: cfg_rdata = 32'h0000_0000;
            endcase
        end
    end

endmodule

`default_nettype wire
