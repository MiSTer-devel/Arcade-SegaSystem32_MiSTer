// v60.sv — NEC V60 core: sequencer wiring fetch/decode (v60_ldec), operand
// resolution (v60_ea), register file (v60_regs) and the verified datapath
// (v60_alu, v60_shifter, v60_muldiv) into an executing CPU.
//
// It implements the instructions the supported games execute, a first set
// of those none of them runs (v60_gen_optab.py, ids 85-116), external
// interrupts and NMI. An instruction the chip has and this core does not
// stops the core in S_TRAP with `trap` set and the exec code on trap_op.
// A reserved opcode, a privileged instruction at a level other than 0
// (halt, in, out, clrtlb, clrtlba) and an illegal level operand (chlvl,
// chka*) take the chip's instruction exceptions (ins_xcp).
//
// Instruction bytes arrive as a 22-byte window at fetch_pc (from the
// prefetch queue, v60_pfu): the longest V60 instruction, two 9-byte
// double-displacement operands plus opcode, format and extension bytes. Data accesses are transactions of 1, 2 or 4
// bytes at any alignment: a one-cycle mem_re/mem_we strobe in an issue
// state, with the data used in the next state. The bus unit (v60_bcu)
// turns them into the real CPU's 16-bit bus cycles. wait_hold freezes the
// core.

module v60 (
    input  logic         clk,
    input  logic         rst,

    output logic [31:0]  fetch_pc,
    input  logic [175:0] fetch_bytes,
    output logic [5:0]   fetch_len,    // decoded length of the instruction
                                       // at fetch_bytes (s32_sys fetch_hold)
    // Control transfer: high for the one clock in which fetch_pc first
    // shows the target of a taken branch, jump, call, return, interrupt or
    // exception. The prefetch unit flushes its queue on it whatever the
    // target, as the real part does (uPD70616 data sheet p.18: "In the
    // event of a control transfer, interrupt or exception, the instruction
    // queue contents are flushed and a demand mode instruction fetch is
    // made"; v60_pfu.sv header for the analyzer capture that shows it).
    // A branch that is not taken is not a transfer.
    output logic         pc_jump,

    output logic         mem_re,
    output logic         mem_we,
    output logic [31:0]  mem_addr,
    output logic [2:0]   mem_size,     // 1, 2 or 4 bytes
    // the transaction is in the I/O address space (in / out, manual
    // p.4-10): the bus unit runs its cycles without the memory fabric
    output logic         mem_io,
    output logic [31:0]  mem_wdata,
    input  logic [31:0]  mem_rdata,    // read data, right-aligned

    // external interrupt (315-5385): level + vector, sampled at
    // instruction boundaries when PSW.IE (bit 18) is set
    input  logic         irq,
    input  logic [2:0]   irq_vector,

    // non-maskable interrupt: the schematic (sheet 7) wires the MB3771
    // power monitor to NMI, and there is no arcade supply to watch, so
    // s32_sys ties it off; the entry path is implemented. Edge-triggered
    // (MAME v60.cpp
    // execute_set_input), fixed vector table slot 2 (v60_do_irq(2)),
    // taken regardless of PSW.IE; further NMIs are held off until
    // RETIS (NEC manual ch.8: "another NMI will not be acknowledged
    // until ... RETIS").
    input  logic         nmi,

    output logic         trap,
    output logic [7:0]   trap_op,

    // bus wait: freezes the FSM exactly where it is (state and all
    // registers preserved) until released — the memory fabric's hold
    input  logic         wait_hold
);

    `include "v60_optab.svh"

    // ---------------------------------------------------------------- state
    typedef enum logic [5:0] {
        S_FETCH, S_DECODE,
        S_OP1_EA, S_OP1_DEF, S_OP1_RD,
        S_OP2_EA, S_OP2_DEF, S_OP2_RD,
        S_EXEC, S_MD_WAIT, S_POP_RD,
        S_RETIS1, S_RETIS2,
        S_WB, S_WB2,
        S_PUSHM, S_POPM, S_POPM_CONSUME,
        S_STR_LEN1, S_STR_LEN2, S_STR_SETUP, S_STR_RD, S_STR_WR,
        S_STR_RD2, S_STR_CMP,
        S_STR_END1, S_STR_END2,
        S_XCP_SBR, S_XCP_VEC, S_XCP_P1, S_XCP_P2, S_XCP_P3,
        S_DVX_RD, S_DVX_WB,
        S_TRAP,
        // appended AFTER S_TRAP so every pre-existing state keeps its
        // encoding (HUD/bench prints of dut.u_v60.state stay comparable)
        S_STR_FILL,
        S_CALL2,                      // call: push next PC, SP -= 8, jump
        S_RET3,                       // ret: SP += 8 + num (after PC, AP pops)
        // movbsu/movbsd (bit-string move, one bit a cycle)
        S_BS_LEN, S_BS_ADDR, S_BS_NEXT, S_BS_CAPS, S_BS_CAPD, S_BS_BIT,
        S_BS_FLUSH, S_BS_END1, S_BS_END2,
        // bit fields (extbf*/insbf*) and the upward bit search (sch*bsu)
        S_BF_LEN, S_BF_RD, S_BF_CAP, S_BF_WR, S_SB_RD, S_SB_CAP, S_SB_BIT,
        // ldtask / sttask TCB walk, and chlvl's fourth (parameter) push
        S_TK_RD, S_TK_CONSUME, S_TK_WR, S_XCP_P4,
        S_HALT,                       // halt: wait for an accepted interrupt
        S_DWELL,                      // execution clocks with no bus work
        // mov.d: the source's two dwords, then the destination's
        S_MOVD_RD, S_MOVD_RD2, S_MOVD_W1, S_MOVD_W2
    } state_e;
    state_e state;

    // ------------------------------------------------- execution dwell
    // Clocks the real execution unit spends that this sequencer has no
    // steps for. The only per-instruction clock counts NEC published are
    // the V70 column of Komoto, Saito and Mine, "Overview of 32-bit
    // V-Series Microprocessor", J. Information Processing 13(2) 1990,
    // Table 4 p.116 and Table 5 p.117 (docs_ref/IPSJ-JIP1302002...; the
    // V60 and V70 share the microprogrammed execution unit, the V70 has a
    // 32-bit, two-clock bus). The rows the execution unit bounds are used
    // here; rows that are bus traffic are left to the bus unit. All
    // counts are V60 clocks from one instruction start to the next, with
    // the prefetch queue full (tools/pcbtests/pt_cpi.py measures them):
    //   MUL.W 23, DIV.W 43   S_MD_WAIT lasts at least md_steps() steps;
    //                        the unit itself needs 9 at 16 MHz. Byte
    //                        and halfword forms scale with the operand
    //                        (two multiplier bits or one quotient bit a
    //                        clock, on NEC's word figures): an
    //                        extrapolation, Q39. The multiply rate is
    //                        the V60's own: second-order Booth, "the
    //                        multiplication operation for 32-bit
    //                        integer is executed in 16 operation clock
    //                        cycles" (Kaneko et al., FJCC 1986 p.1007).
    //   SHA.W 17             DW_SHA steps before the write-back step.
    //                        SHL/ROT/ROTC have no row and keep the
    //                        single-pass cost.
    //   INT response 165     "until handler exec", with five two-clock
    //                        cycles on the V70's bus (acknowledge, vector,
    //                        two pushes, target fetch): 155 clocks that
    //                        are not bus cycles. Here the same accesses
    //                        are an acknowledge cycle this model does not
    //                        run (4), the vector read (two ROM cycles, 8),
    //                        the pushes (four work-RAM cycles, 20) and the
    //                        target fetch (4): 155 + 36 = 191 from the
    //                        accepting S_FETCH to the handler's first
    //                        instruction, when that is one bus word. The
    //                        sequencer and its bus cycles take 38 of them
    //                        (pt_cpi); DW_INT is the rest. The bus unit
    //                        still times the cycles, so a slower stack or
    //                        a longer first instruction adds on top.
    //
    // Rows with data traffic (second pass, 2026-11-10). NEC's count is
    // split into its bus cycles, two clocks each on the V70, and the
    // clocks that are not bus cycles; the latter are the execution unit's
    // and carry over, the former are replaced by this board's cycles,
    // which the bus unit times (a 32-bit access is two cycles on the
    // V60's 16-bit bus). The figures in brackets are that sum with the
    // data in work RAM (five clocks a cycle), the instruction one bus
    // word long and the queue full, which is what pt_cpi measures:
    //   PUSHM 14 + 6N        14 fixed, and 4 clocks plus the write for
    //                        each register [14 + 14N]. The sequencer used
    //                        to scan the 32 mask bits one a clock
    //                        (36 + 9N); it now picks the next register
    //                        with a priority encoder.
    //   POPM 20 + 7N         20 fixed, 5 clocks plus the read each
    //                        [20 + 15N]; was 6 + 11N (register list).
    //   STTASK 200, LDTASK 347 ("max context")  the walk over the task
    //                        control block. The manual's largest TCB
    //                        (Fig. 5-1) is 44 words: TKCW, four stacks, 31
    //                        registers and, in virtual mode, the eight
    //                        area-table registers, which both instructions
    //                        move (p.7-53, p.7-104). Read that way the
    //                        rows are 24 + 4W and 39 + 7W on the V70, with
    //                        whole clocks a word: 2 clocks plus the write
    //                        [24 + 12W] and 5 clocks plus the read
    //                        [39 + 15W]. This board never runs virtual
    //                        mode, so W is 36 at most. If NEC's "max" was
    //                        the 36-word TCB instead, the figures at
    //                        W = 36 would be 488 and 635, not 456 and
    //                        579 (Q39). The fixed parts cannot be told
    //                        from the per-word ones with one figure each.
    //   MOVCU.B 20 + 5N      20 fixed. The per-element part is left at
    //                        its bus cycles [20 + 10N; was 12 + 10N]:
    //                        the V60 packs an aligned byte string into
    //                        word cycles (data sheet p.7 and p.27, Q29),
    //                        which this sequencer does not do, so NEC's
    //                        5N is about 9N here if the V70 packs too and
    //                        11N if it does not; the byte cycles the
    //                        sequencer issues cost 10N. The set-up is used
    //                        for every copy (movcu, movcd, the copy phase
    //                        of movcfu, both element sizes); scans,
    //                        compares and the fill phase have no row.
    //   EXTBFZ 30            28 clocks plus the field's read [38]; was
    //                        bus-bound at 22.
    //   INSBFL 28            24 clocks plus the read and the write [44];
    //                        was 32. extbfs/extbfl and insbfr take the
    //                        figure of their kind.
    // The list and TCB waits must be at least one step: the next register
    // is picked during the wait (the guard below).
    localparam logic [7:0] DW_SHA = 8'd11;
    localparam logic [7:0] DW_INT = 8'd156;
    localparam logic [7:0] DW_PUSHM0 = 8'd9;    // before the first register
    localparam logic [7:0] DW_PUSHM1 = 8'd4;    // after each write
    localparam logic [7:0] DW_POPM0  = 8'd15;
    localparam logic [7:0] DW_POPM1  = 8'd4;    // after each register load
    localparam logic [7:0] DW_STT0   = 8'd19;   // sttask: before TKCW
    localparam logic [7:0] DW_STT1   = 8'd2;    //         after each write
    localparam logic [7:0] DW_LDT0   = 8'd33;   // ldtask: before TKCW
    localparam logic [7:0] DW_LDT1   = 8'd4;    //         after each load
    localparam logic [7:0] DW_MOVC   = 8'd10;   // copy set-up
    localparam logic [7:0] DW_EXTBF  = 8'd20;
    localparam logic [7:0] DW_INSBF  = 8'd17;
`ifndef SYNTHESIS
    initial
        if (DW_PUSHM0 == 8'd0 || DW_PUSHM1 == 8'd0 || DW_POPM0 == 8'd0 ||
            DW_POPM1 == 8'd0 || DW_STT0 == 8'd0 || DW_STT1 == 8'd0 ||
            DW_LDT0 == 8'd0 || DW_LDT1 == 8'd0)
            $error("v60: a list wait of zero steps leaves mask_idx / tk_idx stale");
`endif
    logic [7:0] dw_cnt;               // steps still to wait
    state_e     dw_ret;               // where S_DWELL goes when it is done

    // The next register of a list: the highest set bit (pushm stores R31
    // first) or the lowest (popm, and the TCB walk's 36 slots). Registered
    // into mask_idx / tk_idx during the wait that precedes every access,
    // so the encoder never sits in front of the register file or the bus.
    function automatic logic [4:0] hi_bit32 (input logic [31:0] m);
        hi_bit32 = 5'd0;
        for (int i = 0; i < 32; i++) if (m[i]) hi_bit32 = 5'(i);
    endfunction
    function automatic logic [4:0] lo_bit32 (input logic [31:0] m);
        lo_bit32 = 5'd0;
        for (int i = 31; i >= 0; i--) if (m[i]) lo_bit32 = 5'(i);
    endfunction
    function automatic logic [5:0] lo_bit36 (input logic [35:0] m);
        lo_bit36 = 6'd0;
        for (int i = 35; i >= 0; i--) if (m[i]) lo_bit36 = 6'(i);
    endfunction
    function automatic logic [7:0] md_steps (input logic mul, input logic [1:0] w);
        // S_MD_WAIT steps; the instruction's other six steps make NEC's
        // 23 (multiply) and 43 (divide) for a word
        if (mul) md_steps = (w == 2'd0) ? 8'd5  : (w == 2'd1) ? 8'd9  : 8'd17;
        else     md_steps = (w == 2'd0) ? 8'd13 : (w == 2'd1) ? 8'd21 : 8'd37;
    endfunction

    logic [31:0] pc;
    logic [175:0] iw;
    logic [5:0]  len_q;
    logic [7:0]  exec_q;
    logic [3:0]  ft_q;
    logic [1:0]  s1_q, s2_q;
    logic [4:0]  l1_q, l2_q;

    // ---------------------------------------------------------------- decode
    // ONE length decoder, on the fetch window. Its length is also fetch_len,
    // which s32_sys compares with the prefetch queue's fill (fetch_hold), and
    // its outputs are registered together with iw at the S_FETCH latch, so
    // S_DECODE sees exactly the decode of iw it saw when this decoder sat on
    // iw. Until 2026-10-28 s32_sys ran a second copy on the same window for
    // the length alone (~210 ALMs; docs/corertlcleanup.md C4).
    logic [5:0] f_ilen;
    logic [3:0] f_ftype;
    logic [1:0] f_s1, f_s2;
    logic [4:0] f_am1l, f_am2l;
    logic       f_valid;
    logic [1:0] f_cls1, f_cls2;

    v60_ldec u_ldec (
        .bytes_in(fetch_bytes), .length(f_ilen), .ftype(f_ftype),
        .opsize1(f_s1), .opsize2(f_s2), .am1_len(f_am1l), .am2_len(f_am2l),
        .am1_cls(f_cls1), .am2_cls(f_cls2), .valid(f_valid)
    );
    assign fetch_len = f_ilen;

    // decode(iw), latched with iw in S_FETCH
    logic [5:0] ilen;
    logic [3:0] ftype;
    logic [1:0] s1, s2;
    logic [4:0] am1l, am2l;
    logic       ldec_valid;
    logic [1:0] am1c, am2c;       // AM field classes (v60_ldec am_cls)

    logic [7:0] b0, b1;
    assign b0 = iw[175:168];
    assign b1 = iw[167:160];

    logic [7:0] execop;
    always_comb begin
        execop = v60_exectab(b0);
        if (execop == 8'hFE) begin
            unique case (b0)
                8'h58: execop = v60_exectab_58(b1[4:0]);
                8'h59: execop = v60_exectab_59(b1[4:0]);
                8'h5A: execop = v60_exectab_5A(b1[4:0]);
                8'h5B: execop = v60_exectab_5B(b1[4:0]);
                8'h5C: execop = v60_exectab_5C(b1[4:0]);
                8'h5D: execop = v60_exectab_5D(b1[4:0]);
                8'h5E: execop = v60_exectab_5E(b1[4:0]);
                8'h5F: execop = v60_exectab_5F(b1[4:0]);
                8'hC6: execop = v60_exectab_C6({2'b0, b1[7:5]});
                default: execop = v60_exectab_C7({2'b0, b1[7:5]});
            endcase
        end
    end

    // operand plan, computed at S_DECODE from the latched window:
    //   F1 (b1[7]=0): b1[5]=0 -> op1 = reg field, op2 = AM@2
    //                 b1[5]=1 -> op1 = AM@2,     op2 = reg field
    //   F2: op1 = AM@2 (m=b1[6]); op2 = AM@(2+l1) (m=b1[5])
    //   F3: op1 = AM@1 (m=b0[0]); writeback (if any) targets op1
    //   F4/F5/F6: no AM operands (disp/reg fields read in S_EXEC)
    typedef enum logic [1:0] { OD_NONE, OD_REG, OD_AM } od_e;
    od_e        op1_d, op2_d;
    logic [4:0] op1_regf, op2_regf;
    logic [5:0] op1_off, op2_off;
    logic       op1_m, op2_m;
    logic       wb_to_op1;            // F3 unary/pop: writeback hits op1

    always_comb begin
        op1_d = OD_NONE; op2_d = OD_NONE;
        op1_regf = b1[4:0]; op2_regf = b1[4:0];
        wb_to_op1 = 1'b0;
        unique case (ft_q)
            4'd0: begin                       // F1
                if (b1[5]) begin
                    op1_d = OD_AM;  op2_d = OD_REG;
                end else begin
                    op1_d = OD_REG; op2_d = OD_AM;
                end
            end
            4'd1, 4'd8, 4'd9, 4'd10: begin    // F2 / F7 family
                op1_d = OD_AM; op2_d = OD_AM;
            end
            4'd3: begin                       // F3
                op1_d = OD_AM;
                wb_to_op1 = 1'b1;
            end
            default: ;                        // F4/F5/F6: handled in EXEC
        endcase
    end

    // Each operand's AM offset and m bit, from the decoder's own outputs
    // and latched at S_DECODE (op1_off_q...). They select the AM window
    // (iw_sh), the head of the V60's critical path (offset -> window ->
    // index register -> DSP multiply -> adders -> v60_bcu q1_a, ~30 ns of
    // the 31 ns core period); decoding them from ft_q/l1_q in the operand
    // states put three LUT levels in front of it (STA 2026-10-27, Rad
    // Mobile build: core -0.011 / -0.189 at seeds 1 / 7). iw only changes
    // in S_FETCH, so the latched values equal the old combinational ones
    // for the whole instruction.
    logic [5:0] dec_op1_off, dec_op2_off, op1_off_q, op2_off_q;
    logic       dec_op1_m, dec_op2_m, op1_m_q, op2_m_q;

    always_comb begin
        dec_op1_off = 6'd2; dec_op2_off = 6'd2;
        dec_op1_m = b1[6]; dec_op2_m = b1[5];
        unique case (ftype)
            4'd0:                             // F1: AM op2 (b1[5]=0) is m=b1[6]
                if (!b1[5]) dec_op2_m = b1[6];
            4'd1, 4'd8, 4'd9, 4'd10: begin    // F2 / F7 family
                dec_op2_off = 6'd2 + 6'(am1l);
                // F7a/F7b put an extension byte between the operands; F7c
                // puts its one extension byte after both (MAME
                // F7cDecodeOperands; radmu's `insbfr #1, R11@[R17], #1` is
                // 5D B8 | E1 | CB 71 | 01)
                if (ftype == 4'd8 || ftype == 4'd9)
                    dec_op2_off = 6'd3 + 6'(am1l);           // skip ext byte
            end
            4'd3: begin                       // F3
                dec_op1_off = 6'd1; dec_op1_m = b0[0];
            end
            default: ;
        endcase
    end

    assign op1_off = op1_off_q; assign op2_off = op2_off_q;
    assign op1_m = op1_m_q;     assign op2_m = op2_m_q;

    // ---------------------------------------------------------------- regs
    logic [4:0]  ra_a, ra_b, waddr;
    logic [31:0] rd_a, rd_b, wdata;
    logic        wen;
    logic [31:0] psw;
    logic        psw_wen, flags_wen;
    logic [31:0] psw_wdata;
    logic [3:0]  flags_wdata;
    // ldtask (78) / sttask (79) TCB walk (NEC V60 manual section 5, p.5-1
    // to 5-3; LDTASK p.7-53, STTASK p.7-104). The TCB holds, at ascending
    // addresses from TR: TKCW, then the level stack pointers SYCW.SPSI
    // selects (bit 8 L0SP .. bit 11 L3SP), then the general registers the
    // list operand selects (bit 0 R0 .. bit 30 R30; bit 31 is RFU), so one
    // 36-slot mask walks it: slot 0 TKCW, 1-4 L0SP-L3SP, 5-35 R0-R30. The
    // area table registers are stored only in virtual mode (SYCW.VM), which
    // nothing on System 32 uses.
    logic [35:0] tk_mask;
    logic [5:0]  tk_idx;
    logic [31:0] tk_ptr;
    logic [31:0] sycw;                // v60_regs SYCW view
    logic [4:0]  tkcw_fpt;            // TKCW[8:4], the FP trap enables
    // A privileged-register write is registered (preg_wen lands one cycle
    // after it is set), so a write whose register is not the ldpr operand
    // carries its select in pw_sel_q (ldtask's TR, TKCW and stack pointers)
    logic        pw_ovr_q;
    logic [4:0]  pw_sel_q;
    function automatic logic [4:0] tk_psel (input logic [5:0] slot);
        tk_psel = (slot == 6'd0) ? 5'd8 : {1'b0, slot[3:0]};   // TKCW, L0SP..L3SP
    endfunction
    // ldpr/stpr register ID: a word operand, legal range 0..31 (STPR p.7-103:
    // Illegal Data Field outside it, raised by idf_exec since 2026-11-23, so
    // the instruction never runs with such an ID; the select still maps it
    // to the unassigned 31, which reads 0 and drops a load)
    function automatic logic [4:0] preg_id (input logic [31:0] v);
        preg_id = (|v[31:5]) ? 5'd31 : v[4:0];
    endfunction

    logic [31:0] preg_rdata, preg_wdata;
    logic        preg_wen;
    logic [4:0]  preg_sel_core;
    // Order matters. A registered task-switch write (pw_ovr_q) and the
    // sttask walk's reads come first; then S_XCP_SBR, which must not lose
    // to a stale exec_q: an interrupt is taken in S_FETCH with the PREVIOUS
    // instruction's exec_q still latched, so after an stpr (30) the vector
    // read used to address stpr's register instead of SBR.
    assign preg_sel_core = pw_ovr_q ? pw_sel_q              // ldtask writes
                         : (state == S_TK_WR) ? tk_psel(tk_idx)  // sttask
                         : (state == S_XCP_SBR) ? 5'd5   // irq: SBR
                         : (exec_q == 8'd30) ? preg_id(op1_val)
                         : (exec_q == 8'd53 || exec_q == 8'd77 ||
                            exec_q == 8'd83)
                                               ? 5'd5    // trap/chlvl/brk: SBR
                         : (exec_q == 8'd79) ? 5'd6      // sttask: TR
                         : preg_id(op2_val);
    logic [4:0]  preg_sel;
    // ldpr/stpr reach the stack-pointer register cache; the task walk
    // (ldtask's registered writes, sttask's reads) the live banks
    // (v60_regs header, manual p.8-27)
    logic        preg_cache, sp_save;
    logic        preg_wen_m;
    logic [31:0] preg_wdata_m;
    assign preg_sel = preg_sel_core;
    assign preg_cache = !(pw_ovr_q || state == S_TK_WR);
    assign preg_wen_m = preg_wen;
    assign preg_wdata_m = preg_wdata;

    logic       rf_wen;
    logic [4:0] rf_waddr, rf_ra_a;
    logic [31:0] rf_wdata;
    logic       rf_psw_wen;
    logic [31:0] rf_psw_wdata;
    assign rf_wen   = wen;
    assign rf_waddr = waddr;
    assign rf_wdata = wdata;
    assign rf_ra_a  = ra_a;
    assign rf_psw_wen   = psw_wen;
    assign rf_psw_wdata = psw_wdata;

    v60_regs u_regs (
        .clk(clk), .rst(rst),
        .raddr_a(rf_ra_a), .rdata_a(rd_a),
        .raddr_b(ra_b), .rdata_b(rd_b),
        .wen(rf_wen), .waddr(rf_waddr), .wdata(rf_wdata),
        .psw(psw), .psw_wen(rf_psw_wen), .psw_wdata(rf_psw_wdata),
        .flags_wen(flags_wen), .flags_wdata(flags_wdata),
        .preg_sel(preg_sel), .preg_rdata(preg_rdata),
        .preg_wen(preg_wen_m), .preg_wdata(preg_wdata_m),
        .preg_cache(preg_cache), .sp_save(sp_save),
        .sycw_o(sycw), .tkcw_fpt_o(tkcw_fpt)
    );

    // movbsu (65) / movbsd (66): Format VIIb bit-string operands, resolved
    // in bit-addressing mode (v60_ea header). The bit-string logic
    // instructions (94-107) are the same walk with an operation on each
    // bit: notbs, andbs, andnbs, orbs, ornbs, xorbs, xornbs, each upward
    // (even id) and downward (odd id).
    logic is_bsl, is_bs;
    assign is_bsl = (exec_q >= 8'd94) && (exec_q <= 8'd107);
    assign is_bs = (exec_q == 8'd65) || (exec_q == 8'd66) || is_bsl;
    // extbfs/z/l (67-69): operand 1 is a bit address, operand 2 the word
    // destination. insbfr/l (70/71): operand 1 the word source, operand 2 a
    // bit address. sch0bsu/sch1bsu (72/73): as extbf. adddc/subdc/subrdc
    // (74-76): byte operands, no bit addressing.
    // cmpbfs/z/l (109-111) extract a field as extbf does and compare it
    // with operand 2, a word that is read, not written
    logic is_bf_ext, is_bf_ins, is_sb, is_dc, is_bf_cmp;
    assign is_bf_cmp = (exec_q >= 8'd109) && (exec_q <= 8'd111);
    assign is_bf_ext = ((exec_q >= 8'd67) && (exec_q <= 8'd69)) || is_bf_cmp;
    assign is_bf_ins = (exec_q == 8'd70) || (exec_q == 8'd71);
    assign is_sb     = (exec_q == 8'd72) || (exec_q == 8'd73) ||
                       (exec_q == 8'd121) || (exec_q == 8'd122);
    // sch0bsd / sch1bsd (121/122): the search from the string's last bit
    // downward; sch1bs* look for a one
    logic sb_down, sb_one;
    assign sb_down = (exec_q == 8'd121) || (exec_q == 8'd122);
    assign sb_one  = (exec_q == 8'd73) || (exec_q == 8'd122);
    assign is_dc     = (exec_q >= 8'd74) && (exec_q <= 8'd76);
    // which operand is resolved in bit-addressing mode
    logic bit_op1, bit_op2, ea_bitmode, ea_bitfield;
    assign bit_op1 = is_bs || is_bf_ext || is_sb;
    assign bit_op2 = is_bs || is_bf_ins;
    assign ea_bitmode = (state == S_OP2_EA || state == S_OP2_DEF) ? bit_op2
                                                                  : bit_op1;
    // the bit-FIELD operands (extbf's source, insbf's destination) step
    // [Rn+] / [-Rn] by 4; bit strings (movbs, sch0/1bs) by 1 (v60_ea header)
    assign ea_bitfield = (state == S_OP2_EA || state == S_OP2_DEF) ? is_bf_ins
                                                                   : is_bf_ext;

    // ---------------------------------------------------------------- EA
    logic [79:0] ea_bytes;
    logic        ea_m;
    logic [1:0]  ea_size;
    logic [31:0] ea_out, ea_wb, ea_defidx, ea_bitoff;
    logic [4:0]  ea_regsel, ea_idxsel;
    logic [2:0]  ea_kind;
    logic        ea_wen;
    logic [5:0]  cur_off;             // AM offset for the active operand

    // AM window extraction: bytes at cur_off .. cur_off+9
    logic [175:0] iw_sh;
    assign iw_sh = iw << ({4'b0, cur_off} * 8);
    assign ea_bytes = iw_sh[175:96];

    v60_ea u_ea (
        .am_bytes(ea_bytes), .m(ea_m), .opsize(ea_size),
        .reg_val(rd_b), .idx_val(rd_a), .pc(pc), .bitmode(ea_bitmode),
        .bitfield(ea_bitfield),
        .reg_sel(ea_regsel), .idx_sel(ea_idxsel),
        .ea(ea_out), .ea_kind(ea_kind),
        .base_wb(ea_wb), .base_wen(ea_wen),
        .def_idxoff(ea_defidx), .bit_off(ea_bitoff)
    );

    // ---------------------------------------------------------------- ops
    logic [31:0] op1_val, op2_val;
    logic [31:0] op1_ea_q, op2_ea_q;
    logic        op1_ismem, op2_ismem;
    logic [4:0]  op1_reg_q, op2_reg_q;
    logic        op1_isreg, op2_isreg;

    // ---------------------------------------------------------------- exec
    logic [1:0] exec_width;
    assign exec_width = s2_q;

    logic [31:0] alu_a;
    // unary F3 ops use op1; not/neg (exec 7/6) are two-operand with
    // unary semantics — dst = op(SRC) — so the ALU a-input must be the
    // source even when writeback goes to op2
    assign alu_a = (wb_to_op1 || exec_q == 8'd6 || exec_q == 8'd7)
                 ? op1_val : op2_val;

    logic [31:0] alu_res, sh_res;
    logic [3:0]  alu_fo, sh_fo;

    // addc/subc (exec 58/59) live above the shifter's 10-13 range, so
    // they can't ride exec_q[3:0]; mux them onto ALU ops 10/11
    logic [3:0] alu_op;
    assign alu_op = (exec_q == 8'd58) ? 4'd10
                  : (exec_q == 8'd59) ? 4'd11
                  : (exec_q == 8'd91) ? 4'd2      // caxi: flags of dst - Rn
                  : is_bf_cmp ? 4'd2              // cmpbf: src - field
                  : exec_q[3:0];
    v60_alu u_alu (
        .op(alu_op), .width(exec_width),
        .a(alu_a), .b(op1_val),
        .flags_in(psw[3:0]), .result(alu_res), .flags_out(alu_fo)
    );

    v60_shifter u_sh (
        .op(exec_q[3:0]), .width(exec_width),
        .a(op2_val), .count_in(op1_val[7:0]),
        .flags_in(psw[3:0]), .result(sh_res), .flags_out(sh_fo)
    );

    logic        md_start, md_busy;
    logic [31:0] md_res;
    logic [3:0]  md_fo;

    logic [31:0] md_rem;
    logic        md_zdiv;     // divisor was zero: Integer Zero Divide (#21)
    // rem/remu (exec 56/57, opcodes 50-55) ride the div/divu iteration
    // with mode_rem selecting the remainder output (the coin/start
    // path's credit formatter at 064874 is Golden Axe's first rem.b)
    logic [4:0] md_op;
    // Extended (64-bit) divide family: 54 = divux (unsigned), 55 = divx
    // (signed; Spider-Man's Venom fight uses it). Both use the same 64-bit
    // dividend, the same S_DVX_* states and the same two-destination
    // writeback; only the sign differs, and it travels as a REAL opr.
    logic is_dvx_op;
    assign is_dvx_op = (exec_q == 8'd54) || (exec_q == 8'd60);
    // mulx (80) / mulux (81), NEC manual p.7-67/68: dst.d <- dst.w * src.w,
    // the 64-bit product to Rn (low) and Rn+1 (high), or EA / EA+4. They
    // share divx/divux's two-destination writeback (S_MD_WAIT, S_DVX_WB),
    // but read only the low dword of a memory destination: the multiplicand
    // is a word, so there is no S_DVX_RD high read.
    logic is_mlx_op, is_pair_op;
    assign is_mlx_op  = (exec_q == 8'd80) || (exec_q == 8'd81);
    assign is_pair_op = is_dvx_op || is_mlx_op;

    // Both extended forms pass a real opcode (divux -> OP_DIVU, divx ->
    // OP_DIV) rather than exec_q[4:0], so the unit can tell signed from
    // unsigned extended divide; mode_dvx alone cannot express that.
    assign md_op = (exec_q == 8'd56) ? 5'd16     // rem  -> signed divide
                 : (exec_q == 8'd57) ? 5'd17     // remu -> unsigned divide
                 : (exec_q == 8'd54) ? 5'd17     // divux
                 : (exec_q == 8'd60) ? 5'd16     // divx
                 : (exec_q == 8'd80) ? 5'd14     // mulx  -> signed multiply
                 : (exec_q == 8'd81) ? 5'd15     // mulux -> unsigned multiply
                 : exec_q[4:0];
    v60_muldiv u_md (
        .clk(clk), .rst(rst), .start(md_start),
        .op(md_op), .width(exec_width),
        .a(op2_val), .b(op1_val), .flags_in(psw[3:0]),
        // dvx pair high: register form reads Rn+1 on port A; memory form
        // has the high dword on mem_rdata (read issued in S_DVX_RD)
        .a_hi(op2_isreg ? rd_a : mem_rdata), .mode_dvx(is_dvx_op),
        .mode_rem(exec_q == 8'd56 || exec_q == 8'd57),
        .mode_mlx(is_mlx_op),
        .busy(md_busy), .done(),
        .result(md_res), .rem_out(md_rem), .flags_out(md_fo),
        .zdiv(md_zdiv)
    );

    // ------------------------------------------------------------- helpers
    function automatic logic [31:0] wmask (input logic [1:0] w);
        wmask = (w == 2'd0) ? 32'h0000_00FF
              : (w == 2'd1) ? 32'h0000_FFFF : 32'hFFFF_FFFF;
    endfunction

    function automatic logic [15:0] wmask16 (input logic [1:0] w);
        wmask16 = (w == 2'd0) ? 16'h00FF : 16'hFFFF;
    endfunction

    function automatic logic [31:0] sext (input logic [31:0] v,
                                          input logic [1:0] w);
        unique case (w)
            2'd0: sext = {{24{v[7]}}, v[7:0]};
            2'd1: sext = {{16{v[15]}}, v[15:0]};
            default: sext = v;
        endcase
    endfunction

    function automatic logic cond (input logic [3:0] cc, input logic [3:0] f);
        logic z, s, ov, cy;
        begin
            z = f[0]; s = f[1]; ov = f[2]; cy = f[3];
            unique case (cc)
                4'h0: cond = ov;
                4'h1: cond = !ov;
                4'h2: cond = cy;
                4'h3: cond = !cy;
                4'h4: cond = z;
                4'h5: cond = !z;
                4'h6: cond = cy | z;
                4'h7: cond = !(cy | z);
                4'h8: cond = s;
                4'h9: cond = !s;
                4'hA: cond = 1'b1;
                // cc 0xB is F = constant FALSE on a real V60 (the TRAP site
                // guards it locally as well). Golden Axe uses `setf #B` to
                // store 0; treating 0xB as GT makes it store 1 when GT is true
                // and freezes a boss fight. MAME agrees: setf #B stores 0
                // even with GT-true flags.
                4'hB: cond = 1'b0;
                4'hC: cond = s ^ ov;
                4'hD: cond = !(s ^ ov);
                4'hE: cond = (s ^ ov) | z;
                default: cond = !((s ^ ov) | z);
            endcase
        end
    endfunction

    // second displacement of double-displacement AM (window at mode byte).
    // Its size is the pair's: mode bits 7:5 = 0/1/2 for the Rn forms
    // (m = 1), and the low two bits of FC/FD/FE for the PC forms (manual
    // p.6-30: 11111100 / 11111101 / 11111110 carry 8-, 16- and 32-bit
    // pairs). Before 2026-11-11 the PC forms always took the 32-bit layout,
    // so disp1.8[disp2.8[PC]] and the 16-bit pair added bytes that belong
    // to what follows the operand.
    function automatic logic [31:0] def_disp2 (input logic [79:0] amb);
        logic [1:0] k;
        k = (amb[79:77] == 3'd7) ? amb[73:72] : amb[78:77];
        unique case (k)
            2'd0: def_disp2 = {{24{amb[63]}}, amb[63:56]};
            2'd1: def_disp2 = {{16{amb[47]}}, amb[47:40], amb[55:48]};
            default:
                def_disp2 = {amb[15:8], amb[23:16], amb[31:24], amb[39:32]};
        endcase
    endfunction

    // does this deferred mode add a second displacement after the fetch?
    function automatic logic def_has_d2 (input logic [79:0] amb,
                                         input logic m);
        if (m) def_has_d2 = (amb[79:77] <= 3'd2);            // dbl disp
        else   def_has_d2 = (amb[79:77] == 3'd7) &&
                            (amb[76:72] >= 5'd28);           // PC dbl disp
    endfunction

    // immediates: quick (mode 7 sub 0..15) or sized (sub 20)
    function automatic logic [31:0] am_imm (input logic [79:0] amb,
                                            input logic [1:0] w);
        if (!amb[76])  am_imm = {28'd0, amb[75:72]};         // quick 0..15
        else unique case (w)
            2'd0: am_imm = {24'd0, amb[71:64]};
            2'd1: am_imm = {16'd0, amb[63:56], amb[71:64]};
            default:
                am_imm = {amb[47:40], amb[55:48], amb[63:56], amb[71:64]};
        endcase
    endfunction

    // PSW field mask for updpsw.h/.w (selected by opcode byte)
    function automatic logic [31:0] pswm2 (input logic [7:0] op);
        pswm2 = (op == 8'h4A) ? 32'h0000_FFFF : 32'h00FF_FFFF;
    endfunction

    // Privileged instructions. The manual lists "Privileged Instruction"
    // among the exceptions of sixteen instruction pages; the eleven this
    // core runs are ldpr (p.7-52), stpr (p.7-103), ldtask (p.7-53), sttask
    // (p.7-104), retis (p.7-87), updpsw.w (p.7-117; updpsw.h, opcode 4A,
    // is not: it reaches the low halfword only), halt (p.7-46), in
    // (p.7-47), out (p.7-78), clrtlb and clrtlba (p.7-20, 7-21). The other
    // five (getate, getpte, getra, update, updpte) the core does not have.
    // "A privileged instruction exception will occur if an attempt is made
    // to execute a privileged instruction at an execution level other than
    // level 0" (p.8-7), and the instruction exceptions are "detected
    // before the instruction executes": the test is made on the opcode, in
    // the decode step, and the operands are not evaluated, so that no
    // operand is read and no [Rn+] / [-Rn] register moves. (That the chip
    // tests before it evaluates the operands is the reading of "before the
    // instruction executes"; the manual gives no bus trace.) MAME checks
    // privilege nowhere.
    function automatic logic is_privop (input logic [7:0] ex,
                                        input logic [7:0] op);
        is_privop = (ex == 8'd29)  || (ex == 8'd30)      // ldpr, stpr
                 || (ex == 8'd78)  || (ex == 8'd79)      // ldtask, sttask
                 || (ex == 8'd46)                        // retis
                 || (ex == 8'd43 && op != 8'h4A)         // updpsw.w
                 || (ex == 8'd44)                        // halt
                 || (ex == 8'd112) || (ex == 8'd113)     // in, out
                 || (ex == 8'd116);                      // clrtlb, clrtlba
    endfunction

    // Addressing-mode exceptions (2026-11-23). Every instruction page of
    // the manual has an Addressing Modes table that marks, per operand,
    // each mode valid, X "Illegal Addressing Mode" or a triangle
    // "Reserved Addressing Mode"; v60_amtab is those tables by exec id
    // (docs/v60_amtab.json, generated into v60_optab.svh). An operand's
    // class is its register field's (a register) or its AM field's
    // (v60_ldec am_cls); an encoding with no mode assigned is reserved
    // whatever the instruction ("Reserved opcode exceptions occur when an
    // attempt is made to use a reserved addressing mode", p.8-7).
    // Exceptions #18 (code 1200h) and #19 (1300h), Table 8-1. Like the
    // privilege test they are decided on the instruction's bytes in the
    // decode step and raised at the head of S_EXEC with no operand
    // evaluated ("detected before the instruction executes"). Readings,
    // not quotations: the order (reserved opcode, privilege, reserved
    // mode, illegal mode) and that a reserved mode in either operand
    // comes before an illegal one. Until now the core computed on with an
    // illegal mode and stopped on a reserved one. MAME has neither
    // exception.
    localparam logic [1:0] AC_MEM = 2'd0, AC_REG = 2'd1,
                           AC_IMM = 2'd2, AC_RSV = 2'd3;
    function automatic logic [1:0] am_bad (input logic [1:0] c,
                                           input logic [4:0] t);
        // {reserved, illegal}; t = {rx, mb, ib, ma, ia} of v60_amtab
        unique case (c)
            AC_REG:  am_bad = {1'b0, t[4]};
            AC_MEM:  am_bad = {t[3] & t[1], t[3] & ~t[1]};
            AC_IMM:  am_bad = {t[2] & t[0], t[2] & ~t[0]};
            default: am_bad = 2'b10;
        endcase
    endfunction
    logic [9:0] dec_amt;
    logic [1:0] dec_bad1, dec_bad2;
    logic       dec_rsv, dec_ill;
    always_comb begin
        dec_amt  = v60_amtab(execop);
        dec_bad1 = 2'b00; dec_bad2 = 2'b00;
        unique case (ftype)
            4'd0: begin                       // F1: one AM, one register
                dec_bad1 = am_bad(b1[5] ? am1c : AC_REG, dec_amt[9:5]);
                dec_bad2 = am_bad(b1[5] ? AC_REG : am1c, dec_amt[4:0]);
            end
            4'd1, 4'd8, 4'd9, 4'd10: begin    // F2 / F7 family
                dec_bad1 = am_bad(am1c, dec_amt[9:5]);
                dec_bad2 = am_bad(am2c, dec_amt[4:0]);
            end
            4'd3: dec_bad1 = am_bad(am1c, dec_amt[9:5]);    // F3
            default: ;
        endcase
        dec_rsv = dec_bad1[1] | dec_bad2[1];
        dec_ill = dec_bad1[0] | dec_bad2[0];
    end
    // S_EXEC raises an instruction exception decided in S_DECODE: number
    // xcp_dn (0 reserved opcode, 1 privileged, 2 reserved addressing
    // mode, 3 illegal addressing mode), code 1000h + 100h * n. A register
    // and not a recomputation, so that the step's bus requests are
    // withheld one gate from a flop.
    logic       xcp_dq;
    logic [1:0] xcp_dn;
    // Illegal Data Field (#20, code 1400h) where the manual puts the
    // condition on an operand's VALUE, so it is known only once the
    // operands are in (S_EXEC; chlvl and chka* test theirs in their arms):
    //   test1 / set1 / clr1 / not1 (p.7-113, 7-99, 7-20, 7-75): "An Illegal
    //     Data Field exception occurs if the bit offset is outside the
    //     range 0 to 31", on all four pages and for a register and a
    //     memory base alike. Until 2026-11-23 the core took the offset's
    //     low five bits (MAME shifts by the whole value, which an x86 host
    //     reduces the same way).
    //   stpr (p.7-103): "An Illegal Data Field exception will occur if the
    //     register ID field is not in the range of 0 to 31". ldpr (p.7-52)
    //     lists the exception and gives no condition; its register ID is
    //     the one field it has, so it is read the same way (a reading).
    // Nothing is written: no flag, no destination, no privileged register.
    // The operands were evaluated, so an autoincrement or autodecrement
    // among them has stepped its register (as for chlvl; the manual does
    // not say which side of the step the frame is taken on).
    // The bit fields' test is in S_BF_LEN and retiu's in S_RETIS2.
    logic idf_exec;
    assign idf_exec = (exec_q >= 8'd33 && exec_q <= 8'd36 && (|op1_val[31:5]))
                   || (exec_q == 8'd30 && (|op1_val[31:5]))
                   || (exec_q == 8'd29 && (|op2_val[31:5]));

    // exec classification
    logic is_alu, is_shift, is_md, is_bcc, is_dbcc;
    assign is_alu   = (exec_q <= 8'd9)
                   || (exec_q == 8'd58) || (exec_q == 8'd59);  // addc/subc
    assign is_shift = (exec_q >= 8'd10) && (exec_q <= 8'd13);
    assign is_md    = (exec_q >= 8'd14) && (exec_q <= 8'd17);
    assign is_bcc   = (exec_q[7:4] == 4'h8);
    assign is_dbcc  = (exec_q[7:4] == 4'h9);

    // op1 wants the address, not the value (movea/jmp/jsr)
    logic op1_addr_only;
    assign op1_addr_only =
        (exec_q == 8'd19) || (exec_q == 8'd25) || (exec_q == 8'd26) ||
        (exec_q >= 8'd50 && exec_q <= 8'd52) ||  // movcu/movcd/skpcu
        (exec_q == 8'd55) ||                     // schcu: src string address
                                                 // (it read the first
                                                 // element here until
                                                 // 2026-11-11: a stray bus
                                                 // read, even for length 0)
        (exec_q == 8'd64) ||                     // skpcd: src string address
        (exec_q == 8'd93) ||                     // schcd: src string address
        (exec_q == 8'd112) ||                    // in: the port's address
        (exec_q == 8'd116) ||                    // clrtlb: va is a pointer
        (exec_q == 8'd108) ||                    // chka*: va is a pointer
                                                 // (va.p.r), never read
        (exec_q == 8'd38) ||                     // pop: write-only dest
                                                 // (manual p.7-79 dst.w.w)
        (exec_q == 8'd84) ||                     // mov.d: read in two
                                                 // dwords by S_MOVD_RD/RD2
        (exec_q == 8'd61) ||                     // cmpc: src string address
        (exec_q == 8'd62) ||                     // movcfu: src string address
        (exec_q >= 8'd117 && exec_q <= 8'd120) || // movcs/movcfd/cmpcf/cmpcs
        (exec_q == 8'd63) ||                     // call: target address (op2,
                                                 // the arg list, is address-
                                                 // only via !op2_need_val)
        (exec_q == 8'd82) ||                     // getpsw: write-only dest
                                                 // (MAME WriteAM, no read)
        bit_op1;                                 // movbs/extbf/sch: bit base

    // op2 old value needed from MEMORY (RMW, bit ops, xch, updpsw, test1);
    // register destinations always read via the port (width merge), which
    // is why this term must NOT include the registered op2_isreg flag
    logic op2_need_val;
    // neg (6) and not (7) are ALU operations on the SOURCE (alu_a): their
    // destination is write-only (manual p.7-69 / p.7-72, dst.x.w), so a
    // memory destination is not read first.
    assign op2_need_val =
        (is_alu && exec_q != 8'd6 && exec_q != 8'd7) || is_shift || is_md ||
        (exec_q == 8'd56) || (exec_q == 8'd57) ||   // rem/remu: the dividend
                                                    // (dst.x.rw, manual
                                                    // p.7-84/85). A memory
                                                    // destination was never
                                                    // read until 2026-11-12:
                                                    // the unit divided
                                                    // whatever op2_val last
                                                    // held
        (exec_q >= 8'd33 && exec_q <= 8'd36) ||
        (exec_q == 8'd41) || (exec_q == 8'd43) ||
        (exec_q == 8'd52) || (exec_q == 8'd64) ||   // skpcu/skpcd: char value
        (exec_q == 8'd93) ||                        // schcd: char value
        (exec_q == 8'd108) ||                       // chka*: level.b.r
        is_bf_cmp ||                                // cmpbf: src.w.r
        (exec_q == 8'd55) ||                        // schcu: char value (a
                                                    // memory char was never
                                                    // read until 2026-11-11)
        (exec_q == 8'd29) ||                        // ldpr: regID.w.r in memory
        (exec_q == 8'd77) ||                        // chlvl: arg.b.r
        (exec_q == 8'd78) ||                        // ldtask: TCBptr.w.r
        (exec_q == 8'd91) ||                        // caxi: dst.w.rwi
        is_dc;                                      // adddc/subdc: dst digits

    // adddc/subdc/subrdc (NEC V60 manual ADDDC p.7-6, SUBDC p.7-107, SUBRDC; MAME
    // opADDDC/opSUBDC/opSUBRDC, op7a.hxx): two packed-BCD digits per byte.
    // dst <- dst + src + CY, dst - src - CY, or src - dst - CY, wrapping at
    // 100 with CY as the carry/borrow. The mask pattern (extension byte) is
    // ignored, as MAME ignores it: Rad Mobile passes #0, which masks nothing.
    // Invalid digits raise a Decimal Format exception on the real CPU; like
    // MAME, this computes with them instead (docs/radm-bringup.md §4).
    function automatic logic [7:0] bcd_val (input logic [7:0] b);
        bcd_val = 8'(b[7:4]) * 8'd10 + 8'(b[3:0]);
    endfunction
    logic [8:0]  dc_sum;              // signed 9-bit work value
    logic [7:0]  dc_bin, dc_res;
    logic        dc_cy;
    always_comb begin
        unique case (exec_q)
            8'd74:   dc_sum = 9'(bcd_val(op1_val[7:0])) + 9'(bcd_val(op2_val[7:0]))
                              + 9'(psw[3]);
            8'd76:   dc_sum = 9'(bcd_val(op1_val[7:0])) - 9'(bcd_val(op2_val[7:0]))
                              - 9'(psw[3]);
            default: dc_sum = 9'(bcd_val(op2_val[7:0])) - 9'(bcd_val(op1_val[7:0]))
                              - 9'(psw[3]);
        endcase
        if (exec_q == 8'd74) begin
            dc_cy  = (dc_sum >= 9'd100);
            dc_bin = dc_cy ? 8'(dc_sum - 9'd100) : dc_sum[7:0];
        end else begin
            dc_cy  = dc_sum[8];                     // negative: borrow
            dc_bin = dc_cy ? 8'(dc_sum + 9'd100) : dc_sum[7:0];
        end
        dc_res = {4'(dc_bin / 8'd10), 4'(dc_bin % 8'd10)};
    end

    // cvtd.pz / cvtd.zp results (driven below, where the Format VIIc
    // extension byte is in scope)
    logic [15:0] cvtd_pz;
    logic [7:0]  cvtd_zp;

    // combinational execute result + flags
    logic [31:0] exec_res;
    logic [3:0]  exec_flags;
    logic        exec_setflags, exec_wb;
    logic [31:0] tv;

    always_comb begin
        exec_res = op1_val;
        exec_flags = psw[3:0];
        exec_setflags = 1'b0;
        exec_wb = 1'b1;
        tv = 32'd0;
        if (is_alu) begin
            exec_res = alu_res; exec_flags = alu_fo;
            exec_setflags = 1'b1;
            exec_wb = (exec_q != 8'd2);                     // cmp: no wb
        end else if (is_shift) begin
            exec_res = sh_res; exec_flags = sh_fo; exec_setflags = 1'b1;
        end else if (is_md) begin
            exec_res = md_res; exec_flags = md_fo; exec_setflags = 1'b1;
        end else begin
            unique case (exec_q)
                8'd18: exec_res = op1_val;                  // mov
                8'd19: exec_res = op1_ea_q;                 // movea
                8'd20: exec_res = op1_val & wmask(s1_q);    // movz
                8'd21: exec_res = sext(op1_val, s1_q);      // movs
                8'd22: begin                                // movt
                    // OV set when a truncated bit differs from the sign of
                    // the result, cleared otherwise; CY/S/Z unchanged
                    // (manual p.7-62; never written before 2026-11-11)
                    exec_res = op1_val;
                    tv = sext(op1_val, s1_q);
                    exec_flags = {psw[3],
                                  (s2_q == 2'd0)
                                      ? (tv[31:7]  != 25'd0 && tv[31:7]  != 25'h1FF_FFFF)
                                      : (tv[31:15] != 17'd0 && tv[31:15] != 17'h1_FFFF),
                                  psw[1:0]};
                    exec_setflags = 1'b1;
                end
                8'd23: exec_res = {op1_val[7:0], op1_val[15:8],
                                   op1_val[23:16], op1_val[31:24]}; // rvbyt
                8'd30: exec_res = preg_rdata;               // stpr
                8'd32: begin                                // test
                    tv = op1_val & wmask(s1_q);
                    exec_flags = {2'b00,
                                  (s1_q == 2'd0) ? tv[7]
                                : (s1_q == 2'd1) ? tv[15] : tv[31],
                                  tv == 32'd0};
                    exec_setflags = 1'b1;
                    exec_wb = 1'b0;
                end
                8'd33: begin                                // test1
                    exec_flags = {op2_val[op1_val[4:0]], psw[2],
                                  psw[1], ~op2_val[op1_val[4:0]]};
                    exec_setflags = 1'b1;
                    exec_wb = 1'b0;
                end
                8'd34: begin                                // set1
                    exec_res = op2_val | (32'd1 << op1_val[4:0]);
                    exec_flags = {op2_val[op1_val[4:0]], psw[2],
                                  psw[1], ~op2_val[op1_val[4:0]]};
                    exec_setflags = 1'b1;
                end
                8'd35: begin                                // clr1
                    exec_res = op2_val & ~(32'd1 << op1_val[4:0]);
                    exec_flags = {op2_val[op1_val[4:0]], psw[2],
                                  psw[1], ~op2_val[op1_val[4:0]]};
                    exec_setflags = 1'b1;
                end
                8'd36: begin                                // not1
                    exec_res = op2_val ^ (32'd1 << op1_val[4:0]);
                    exec_flags = {op2_val[op1_val[4:0]], psw[2],
                                  psw[1], ~op2_val[op1_val[4:0]]};
                    exec_setflags = 1'b1;
                end
                8'd42: exec_res = {31'd0, cond(op1_val[3:0], psw[3:0])};
                8'd114: begin                               // cvtd.pz
                    // Z unchanged if the source is zero, else cleared
                    exec_res = {16'd0, cvtd_pz};
                    exec_flags = {psw[3:1],
                                  psw[0] & (op1_val[7:0] == 8'd0)};
                    exec_setflags = 1'b1;
                end
                8'd115: begin                               // cvtd.zp
                    // Z unchanged if the result is zero, else cleared
                    exec_res = {24'd0, cvtd_zp};
                    exec_flags = {psw[3:1], psw[0] & (cvtd_zp == 8'd0)};
                    exec_setflags = 1'b1;
                end
                8'd85: exec_res = {24'd0, op1_val[0], op1_val[1], op1_val[2],
                                   op1_val[3], op1_val[4], op1_val[5],
                                   op1_val[6], op1_val[7]};         // rvbit
                8'd90: begin                                // tasi
                    // flags <- dst - FFh, a byte compare (manual p.7-110);
                    // dst <- FFh. dst - FFh is dst + 1 in eight bits: borrow
                    // unless dst is FFh, overflow from 7Fh only.
                    tv = {24'd0, op1_val[7:0] + 8'd1};
                    exec_res = 32'h0000_00FF;
                    exec_flags = {op1_val[7:0] != 8'hFF,
                                  !op1_val[7] && tv[7],
                                  tv[7], op1_val[7:0] == 8'hFF};
                    exec_setflags = 1'b1;
                end
                8'd74, 8'd75, 8'd76: begin                  // adddc/subdc/subrdc
                    exec_res = {24'd0, dc_res};
                    // CY = carry/borrow; Z cleared by a non-zero result or a
                    // carry, otherwise unchanged; OV, S unchanged
                    exec_flags = {dc_cy, psw[2], psw[1],
                                  psw[0] & (dc_res == 8'd0) & !dc_cy};
                    exec_setflags = 1'b1;
                end
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------ FSM regs
    logic [31:0] wb_res_q;            // result captured for WB states
    logic [31:0] mask_q;              // pushm/popm register mask
    logic [4:0]  mask_idx;            // the register being stored / loaded
    logic [31:0] sp_shadow;           // SP tracker across pushm/popm

    // NMI edge detect + pend/busy
    logic nmi_q, nmi_pend, nmi_busy;
    logic xcp_nmi;                    // this entry is the NMI
    logic xcp_zdv;                    // this entry is an Integer exception
                                      // (#21: Zero Divide, or brkv's Overflow)
    logic xcp_fpx;                    // ... a floating point one (#22, trapfl)
    // ... an instruction exception: slot 16 + xcp_ixn of the system base
    // table (0 reserved instruction, 1 privileged instruction, 3 illegal
    // addressing mode, 4 illegal data field)
    logic       xcp_ins;
    logic [2:0] xcp_ixn;

    // exception dispatch working registers
    logic [31:0] xcp_oldpsw, xcp_vecaddr, xcp_tgt;
    logic [31:0] xcp_code;
    logic        xcp_irq;             // 1 = external interrupt entry
    logic        xcp_parm;            // chlvl: an exception parameter word
    logic [31:0] xcp_parw;            // is pushed above the code word
    logic [2:0]  xcp_vecq;
    logic        dvx_ph;              // divux mem writeback phase (0=quot)

    // string-op working registers (movcu/movcd/skpcu/schcu/cmpc)
    logic [1:0]  str_mode;            // 0 = up-copy, 1 = down-copy, 2 = scan,
                                      // 3 = compare (cmpc)
    logic        str_fill;            // movcfu: up-copy, then fill the rest
                                      // of dst with R26 (S_STR_FILL)
    logic [31:0] str_c1;              // cmpc: src element awaiting its dst
    logic        str_stop;            // movcs / cmpcs: R26 is a stop character
    logic [15:0] str_ch;              // R26's element (the fill or stop
                                      // character), taken at S_STR_SETUP
    logic        str_e1, str_e2;      // cmpcf: the src / dst string is used
                                      // up, the fill character stands in
    logic        str_search;          // scan polarity: 0 = skip (stop on !=),
                                      // 1 = search (stop on ==)  [schcu]
    logic        str_down;            // scan from the tail (skpcd)
    logic [31:0] str_base1, str_base2;
    logic [31:0] str_i;               // element index
    logic [31:0] str_cnt, str_len2;   // len1 (element count) and len2
    logic [31:0] str_dest;            // min(len1,len2) for copies
    logic [31:0] str_elem;            // element size in bytes
    logic [7:0]  ext1_b, ext2_b;      // F7a length extension bytes
    logic        str_cf;              // cmpcf
    assign str_cf = (str_mode == 2'd3) && str_fill;
    // the walk's length: the shorter string's, cmpcf the longer's
    logic [31:0] str_lim;
    assign str_lim = ((str_len2 < str_cnt) ^ str_cf) ? str_len2 : str_cnt;
    // S_STR_CMP: the dst element (cmpcf: or the fill character), and
    // cmpcs's "stop character in either element"
    logic [31:0] cmp_c2;
    logic        cmp_sd;
    assign cmp_c2 = (str_cf && str_e2) ? {16'd0, str_ch}
                                       : mem_rdata & wmask(s2_q);
    assign cmp_sd = str_stop && (str_c1[15:0] == str_ch ||
                                 cmp_c2[15:0] == str_ch);

    // bit-string (movbsu/movbsd) working registers. Each operand resolves to
    // a byte base (op1/op2_ea_q) plus a signed bit offset (bs_off1/2); the
    // loop keeps the current source and destination bytes cached, as MAME's
    // opMOVBSU/D (op7a.hxx) does, and moves one bit per cycle.
    logic [31:0] bs_off1, bs_off2;    // signed bit offsets from the bases
    logic [31:0] bs_len, bs_i;
    logic [31:0] bs_sa, bs_da, bs_wa; // src byte, dst byte, dst byte to write
    logic [2:0]  bs_sb, bs_db;        // bit positions within them
    logic [7:0]  bs_sd, bs_dd;        // cached src / dst bytes
    logic        bs_needs, bs_needd, bs_wpend;
    logic        bs_down;
    logic        bf_done;             // cmpbf: the field is in op1_val
    logic [2:0]  bs_op;               // 0 move, 1 not, 2 and, 3 and-not,
                                      // 4 or, 5 or-not, 6 xor, 7 xor-not
    logic [31:0] bs_o1, bs_o2;        // offsets moved to the starting bit
    assign bs_o1 = bs_off1 + (bs_down ? bs_len - 32'd1 : 32'd0);
    assign bs_o2 = bs_off2 + (bs_down ? bs_len - 32'd1 : 32'd0);

    // bit fields (extbfs/z/l, insbfr/l; NEC V60 manual EXTBF p.7-41 and INSBF
    // p.7-49; MAME opEXTBF*/opINSBF*, op7a.hxx). The field is blen bits at
    // bit (offset & 7) of the unaligned dword at base + (offset >>> 3); the
    // manual requires offset + length <= 32 (else an Illegal Data Field
    // exception), so one dword access holds every legal field. Flags
    // unchanged. The working registers are movbs's: bs_len = blen,
    // bs_sa = the dword's (or, for sch*bsu, the current byte's) address,
    // bs_sb = the bit, bs_sd = the cached byte, bs_i = the bit count.
    logic [31:0] bf_mask, bf_fld, bf_res, bf_src, bf_ins;
    logic [5:0]  bf_n;                // blen clipped to 32
    always_comb begin
        bf_n    = (bs_len > 32'd32) ? 6'd32 : bs_len[5:0];
        bf_mask = (bf_n == 6'd32) ? 32'hFFFF_FFFF : ((32'd1 << bf_n) - 32'd1);
        bf_fld  = (mem_rdata >> bs_sb) & bf_mask;
        unique case (exec_q)
            8'd67, 8'd109:
                   bf_res = bf_fld | ((bf_n != 6'd0 && bf_fld[bf_n - 6'd1])
                                      ? ~bf_mask : 32'd0);   // sign extend
            8'd69, 8'd111:
                   bf_res = (bf_n == 6'd0) ? 32'd0
                                           : bf_fld << (6'd32 - bf_n); // left
            default: bf_res = bf_fld;                         // zero extend
        endcase
        // insbfl takes the field from the top of the source word
        bf_src = (exec_q == 8'd71) ? (op1_val >> (6'd32 - bf_n)) : op1_val;
        bf_ins = (mem_rdata & ~(bf_mask << bs_sb))
               | ((bf_src & bf_mask) << bs_sb);
    end

    // element addresses per mode. The down-copy and the downward scan
    // walk high-to-low, each string from its own tail: MOVC p.7-56,
    // "Character string transfers are initiated ... from the tail end of
    // the strings in the address decrement mode. The number of characters
    // copied is the minimum of the source and the destination string
    // lengths", and R28 / R27 end one element below the last one moved
    // (S_STR_END1/END2). Until 2026-11-23 a down-copy with two different
    // lengths moved the HEAD min(slen, dlen) elements of both strings, as
    // MAME's opMOVSTRDB/DH do, while leaving R28 / R27 as a move from the
    // tails does (MAME's own formulas); with equal lengths, the only case
    // a game is seen to run, the two are the same (OPEN-QUESTIONS Q68).
    //
    // An element is one byte or two, so an index times the size is a shift
    // (str_x). Written as `index * str_elem` until 2026-11-23, which
    // synthesis built as 32-bit products in DSP blocks.
    function automatic logic [31:0] str_x (input logic [31:0] v);
        str_x = str_elem[1] ? {v[30:0], 1'b0} : v;
    endfunction
    // One index and one adder a string. The index is str_i, except
    //   - R28 after a fill (movcfu / movcfd, S_STR_END1): where the move
    //     ended, str_dest; str_i has run on through the fill;
    //   - cmpcf: a used-up string is not read any more, and its pointer
    //     ends just past its last element, at its own length.
    // So the same two addresses serve the walk and R28 / R27 at its end.
    logic [31:0] str_j1, str_j2, str_a1, str_a2;
    always_comb begin
        str_j1 = (state == S_STR_END1 && str_fill && !str_mode[1])
                 ? str_dest
               : (str_cf && str_e1) ? str_cnt : str_i;
        str_j2 = (str_cf && str_e2) ? str_len2 : str_i;
        str_a1 = str_base1 + str_x((str_mode == 2'd1 || str_down)
                                   ? str_cnt - 32'd1 - str_j1 : str_j1);
        str_a2 = str_base2 + str_x((str_mode == 2'd1)
                                   ? str_len2 - 32'd1 - str_j2 : str_j2);
    end

    // branch displacement (F4a/F4b at byte 1); F6 disp16 at byte 2
    logic [31:0] disp_f4, disp_f6;
    assign disp_f4 = (ft_q == 4'd4)
        ? {{24{iw[167]}}, iw[167:160]}
        : {{16{iw[159]}}, iw[159:152], iw[167:160]};
    assign disp_f6 = {{16{iw[151]}}, iw[151:144], iw[159:152]};

    // F7a length-extension bytes: at 2+l1 and 3+l1+l2
    logic [175:0] iw_e1, iw_e2;
    assign iw_e1 = iw << ((6'd2 + {1'b0, l1_q}) * 8);
    assign iw_e2 = iw << ((6'd3 + {1'b0, l1_q} + {1'b0, l2_q}) * 8);
    assign ext1_b = iw_e1[175:168];
    assign ext2_b = iw_e2[175:168];
    // F7c's one extension byte follows both operands (2+l1+l2): insbf's blen
    logic [175:0] iw_e3;
    logic [7:0]   ext3_b, bf_ext;
    assign iw_e3 = iw << ((6'd2 + {1'b0, l1_q} + {1'b0, l2_q}) * 8);
    assign ext3_b = iw_e3[175:168];
    assign bf_ext = is_bf_ins ? ext3_b : ext1_b;

    // CVTD (NEC V60 manual p.7-31 CVTD.PZ, p.7-32 CVTD.ZP; Format VIIc,
    // the extension byte is the pattern operand, pat.b.r: like the other
    // Format VII byte operands, a 7-bit immediate, or with bit 7 set the
    // register it names, which S_EXEC puts on port A; a zone such as
    // F0h can only come from a register). Packed to zoned: the byte's
    // high digit goes to the low byte of the halfword and its low digit
    // to the high byte, each ORed with the pattern. Zoned to packed: the
    // reverse, from the low nibble of each byte. The chip first checks
    // the digits (0-9) and, for zoned data, the zone nibbles against the
    // pattern's, and raises Decimal Format with the destination
    // unchanged; like MAME (opCVTDPZ / opCVTDZP) and like adddc here,
    // the core computes with what it is given instead.
    logic [7:0] cvtd_pat;
    assign cvtd_pat = ext3_b[7] ? rd_a[7:0] : {1'b0, ext3_b[6:0]};
    assign cvtd_pz = {{4'd0, op1_val[3:0]} | cvtd_pat,
                      {4'd0, op1_val[7:4]} | cvtd_pat};
    assign cvtd_zp = {op1_val[3:0], op1_val[11:8]};

    assign fetch_pc = pc;

    // ---------------------------------------------------- comb port drive
    // mem/reg port routing per state
    always_comb begin
        mem_re = 1'b0; mem_we = 1'b0; mem_io = 1'b0;
        mem_addr = 32'd0; mem_size = 3'd4; mem_wdata = 32'd0;
        ra_a = 5'd0;
        ra_b = ea_regsel;
        if (state == S_OP1_EA || state == S_OP2_EA ||
            state == S_OP1_DEF || state == S_OP2_DEF)
            ra_a = ea_idxsel;             // index register (indexed modes;
                                          // deferred-indexed needs it at
                                          // stage 2 for *ptr + Rx*size)
        if (state == S_OP1_EA && op1_d == OD_REG) ra_b = op1_regf;
        if (state == S_OP2_EA && op2_d == OD_REG) ra_b = op2_regf;
        cur_off = op1_off; ea_m = op1_m; ea_size = s1_q;

        unique case (state)
            S_OP1_EA: begin
                cur_off = op1_off; ea_m = op1_m; ea_size = s1_q;
                // reads only when operand 1 really is an AM field — with a
                // register-field operand the EA unit is looking at operand
                // 2's bytes and must not touch the bus (MMIO side effects)
                if (op1_d == OD_AM) begin
                    if (ea_kind == 3'd0 && !op1_addr_only) begin
                        mem_re = 1'b1; mem_addr = ea_out;
                        mem_size = 3'(1 << s1_q);
                    end else if (ea_kind == 3'd3) begin
                        mem_re = 1'b1; mem_addr = ea_out; mem_size = 3'd4;
                    end
                end
            end
            S_OP1_DEF: begin
                cur_off = op1_off; ea_m = op1_m; ea_size = s1_q;
                if (!op1_addr_only) begin
                    mem_re = 1'b1; mem_size = 3'(1 << s1_q);
                    mem_addr = mem_rdata + ea_defidx +
                        (def_has_d2(ea_bytes, op1_m) ? def_disp2(ea_bytes) : 32'd0);
                end
            end
            S_OP2_EA: begin
                cur_off = op2_off; ea_m = op2_m; ea_size = s2_q;
                if (op2_d == OD_AM) begin
                    if (ea_kind == 3'd0 && op2_need_val) begin
                        mem_re = 1'b1; mem_addr = ea_out;
                        mem_size = 3'(1 << s2_q);
                    end else if (ea_kind == 3'd3) begin
                        mem_re = 1'b1; mem_addr = ea_out; mem_size = 3'd4;
                    end
                end
            end
            S_OP2_DEF: begin
                cur_off = op2_off; ea_m = op2_m; ea_size = s2_q;
                if (op2_need_val) begin
                    mem_re = 1'b1; mem_size = 3'(1 << s2_q);
                    mem_addr = mem_rdata + ea_defidx +
                        (def_has_d2(ea_bytes, op2_m) ? def_disp2(ea_bytes) : 32'd0);
                end
            end
            S_EXEC: begin
                ra_a = 5'd31;                       // SP for push/rsr/bsr
                if (is_dbcc || exec_q == 8'h31) ra_a = b1[4:0];
                if (is_dvx_op) ra_a = op2_reg_q + 5'd1;  // pair high
                if (exec_q == 8'd46 || exec_q == 8'd92) begin
                    // retis / retiu: pop PC
                    mem_re = 1'b1; mem_addr = rd_a; mem_size = 3'd4;
                end
                if (exec_q == 8'd86) begin          // dispose: FP <- [FP]
                    ra_a = 5'd30;
                    mem_re = 1'b1; mem_addr = rd_a; mem_size = 3'd4;
                end
                if (exec_q == 8'd87) begin          // prepare: [-SP] <- FP
                    ra_b = 5'd30;
                    mem_we = 1'b1; mem_addr = rd_a - 32'd4; mem_size = 3'd4;
                    mem_wdata = rd_b;
                end
                if (exec_q == 8'd91) ra_a = 5'd28;  // caxi: R28 for the store
                if (exec_q == 8'd114) ra_a = ext3_b[4:0];   // cvtd.pz: the
                                                    // pattern's register
                // in / out: one access in the I/O space, at the port
                // operand's address (withheld below when the step raises
                // an exception)
                if (exec_q == 8'd112) begin
                    mem_re = 1'b1; mem_io = 1'b1;
                    mem_addr = op1_ea_q; mem_size = 3'(1 << s1_q);
                end
                if (exec_q == 8'd113) begin
                    mem_we = 1'b1; mem_io = 1'b1;
                    mem_addr = op2_ea_q; mem_size = 3'(1 << s2_q);
                    mem_wdata = op1_val;
                end
                if (exec_q == 8'd27 || exec_q == 8'd45) begin
                    // rsr / ret: pop PC (ret then pops AP via S_RETIS1/2)
                    mem_re = 1'b1; mem_addr = rd_a; mem_size = 3'd4;
                end
                if (exec_q == 8'd84) begin          // mov.d
                    ra_a = op1_reg_q + 5'd1;        // register source: high
                    if (op1_ismem) begin            // memory source: low
                        mem_re = 1'b1; mem_addr = op1_ea_q; mem_size = 3'd4;
                    end
                end
                if (exec_q == 8'd63) begin          // call: [-SP] <- AP
                    ra_b = 5'd29;
                    mem_we = 1'b1; mem_addr = rd_a - 32'd4; mem_size = 3'd4;
                    mem_wdata = rd_b;
                end
                if (exec_q == 8'd38) begin          // pop: read [SP]
                    mem_re = 1'b1; mem_addr = rd_a; mem_size = 3'd4;
                end
                if (exec_q == 8'd37 || exec_q == 8'd24 || exec_q == 8'd26) begin
                    // push / bsr / jsr: write word at SP-4
                    mem_we = 1'b1; mem_addr = rd_a - 32'd4; mem_size = 3'd4;
                    mem_wdata = (exec_q == 8'd37) ? op1_val
                                                  : pc + {26'd0, len_q};
                end
                if (is_pair_op && op2_ismem) begin
                    // divx/divux memory form: read dividend low dword;
                    // mulx/mulux: the multiplicand word
                    mem_re = 1'b1; mem_addr = op2_ea_q; mem_size = 3'd4;
                end
                // the step raises an instruction exception decided in
                // S_DECODE: no operand was evaluated and nothing of the
                // instruction reaches the bus
                if (xcp_dq) begin
                    mem_re = 1'b0; mem_we = 1'b0; mem_io = 1'b0;
                end
            end
            S_DVX_RD: begin
                // dividend high dword; lands on mem_rdata during the
                // muldiv start cycle (a_hi mux above). Not for mulx/mulux,
                // whose memory destination is only read for its low word.
                if (is_dvx_op) begin
                    mem_re = 1'b1; mem_addr = op2_ea_q + 32'd4; mem_size = 3'd4;
                end
            end
            S_MOVD_RD: begin                        // mov.d: source high
                mem_re = 1'b1; mem_addr = op1_ea_q + 32'd4; mem_size = 3'd4;
            end
            S_MOVD_W1: begin                        // mov.d: low dword out
                if (op2_ismem) begin
                    mem_we = 1'b1; mem_addr = op2_ea_q; mem_size = 3'd4;
                    mem_wdata = op1_val;
                end
            end
            S_MOVD_W2: begin                        // mov.d: high dword out
                if (op2_ismem) begin
                    mem_we = 1'b1; mem_addr = op2_ea_q + 32'd4; mem_size = 3'd4;
                    mem_wdata = op2_val;
                end
            end
            S_DVX_WB: begin
                if (op2_ismem) begin
                    // quotient at EA, remainder at EA+4 (MAME opDIVUX)
                    mem_we = 1'b1; mem_size = 3'd4;
                    mem_addr  = dvx_ph ? op2_ea_q + 32'd4 : op2_ea_q;
                    mem_wdata = dvx_ph ? md_rem : md_res;
                end
            end
            S_MD_WAIT: begin
                // divx/divux: muldiv captures operands on its start cycle,
                // which lands here - keep the pair-high register on port A
                if (is_dvx_op) ra_a = op2_reg_q + 5'd1;
            end
            S_RETIS1: begin
                ra_a = 5'd31;                       // pop PSW at SP+4
                mem_re = 1'b1; mem_addr = rd_a + 32'd4; mem_size = 3'd4;
            end
            S_RETIS2: ra_a = 5'd31;                 // SP += 8 + adj needs SP
            S_CALL2: begin                          // call: [-SP] <- next PC
                ra_a = 5'd31;                       // (SP not yet written)
                mem_we = 1'b1; mem_addr = rd_a - 32'd8; mem_size = 3'd4;
                mem_wdata = pc + {26'd0, len_q};
            end
            S_RET3: ra_a = 5'd31;                   // ret: SP += 8 + num
            S_WB: begin
                if ((wb_to_op1 ? op1_ismem : op2_ismem)) begin
                    mem_we = 1'b1;
                    mem_addr = wb_to_op1 ? op1_ea_q : op2_ea_q;
                    // destination size follows the destination operand
                    // (pop is F3: dest = op1 word, but s2 = byte)
                    mem_size = 3'(1 << (wb_to_op1 ? s1_q : s2_q));
                    mem_wdata = wb_res_q;
                end
            end
            S_WB2: begin                            // xch second write
                if (op1_ismem) begin
                    mem_we = 1'b1; mem_addr = op1_ea_q;
                    mem_size = 3'(1 << s1_q);
                    mem_wdata = op2_val;
                end
            end
            S_XCP_VEC: begin
                mem_re = 1'b1; mem_addr = xcp_vecaddr; mem_size = 3'd4;
            end
            // Exception frame (NEC manual Fig. 8-3, Table p.8-17), from the
            // top: [parameter,] code|count, PSW, PC. chlvl's parameter sits
            // above the code word, so its other three pushes move down 4.
            S_XCP_P1: begin
                ra_a = 5'd31;
                mem_we = 1'b1; mem_size = 3'd4;
                mem_addr = rd_a - 32'd4 - (xcp_parm ? 32'd4 : 32'd0);
                mem_wdata = xcp_irq ? xcp_oldpsw : xcp_code;
            end
            S_XCP_P2: begin
                ra_a = 5'd31;
                mem_we = 1'b1; mem_size = 3'd4;
                mem_addr = rd_a - 32'd8 - (xcp_parm ? 32'd4 : 32'd0);
                mem_wdata = xcp_irq ? pc : xcp_oldpsw;
            end
            S_XCP_P3: begin
                ra_a = 5'd31;
                mem_we = 1'b1; mem_size = 3'd4;
                mem_addr = rd_a - 32'd12 - (xcp_parm ? 32'd4 : 32'd0);
                mem_wdata = pc + {26'd0, len_q};
            end
            S_XCP_P4: begin                         // chlvl parameter
                ra_a = 5'd31;
                mem_we = 1'b1; mem_addr = rd_a - 32'd4; mem_size = 3'd4;
                mem_wdata = xcp_parw;
            end
            S_TK_RD: begin                          // ldtask: next TCB word
                if (dw_cnt == 8'd0 && tk_mask != 36'd0) begin
                    mem_re = 1'b1; mem_addr = tk_ptr; mem_size = 3'd4;
                end
            end
            S_TK_WR: begin                          // sttask: next TCB word
                ra_a = 5'(tk_idx - 6'd5);
                if (dw_cnt == 8'd0 && tk_mask != 36'd0) begin
                    mem_we = 1'b1; mem_addr = tk_ptr; mem_size = 3'd4;
                    mem_wdata = (tk_idx < 6'd5) ? preg_rdata : rd_a;
                end
            end
            S_STR_LEN1: if (ext1_b[7]) ra_a = ext1_b[4:0];
            S_STR_LEN2: if (ext2_b[7]) ra_a = ext2_b[4:0];
            S_STR_SETUP: ra_a = 5'd26;              // fill / stop character
            S_STR_RD: begin
                // cmpcf past the end of the src string: no read, the fill
                // character is compared (S_STR_WR)
                mem_re = !(str_cf && str_e1); mem_addr = str_a1;
                mem_size = str_elem[2:0];
            end
            S_STR_WR: begin
                if (!str_mode[1]) begin             // copies only (0/1)
                    mem_we = 1'b1; mem_addr = str_a2;
                    mem_size = str_elem[2:0]; mem_wdata = mem_rdata;
                end
            end
            S_STR_RD2: begin                        // cmpc: dst element
                mem_re = !(str_cf && str_e2); mem_addr = str_a2;
                mem_size = str_elem[2:0];
            end
            S_STR_FILL: begin                       // movcfu: dst[i] = R26
                ra_a = 5'd26;
                mem_we = 1'b1; mem_addr = str_a2;
                mem_size = str_elem[2:0]; mem_wdata = rd_a;
            end
            S_BS_LEN: if (ext1_b[7]) ra_a = ext1_b[4:0];
            S_BS_NEXT: begin
                // priority: a new source byte, then the finished destination
                // byte, then the new destination byte (MAME's order within
                // one bit: src refill first, then dst write + refill)
                if (bs_needs) begin
                    mem_re = 1'b1; mem_addr = bs_sa; mem_size = 3'd1;
                end else if (bs_wpend) begin
                    mem_we = 1'b1; mem_addr = bs_wa; mem_size = 3'd1;
                    mem_wdata = {24'd0, bs_dd};
                end else if (bs_needd) begin
                    mem_re = 1'b1; mem_addr = bs_da; mem_size = 3'd1;
                end
            end
            S_BS_FLUSH: begin
                mem_we = 1'b1; mem_addr = bs_da; mem_size = 3'd1;
                mem_wdata = {24'd0, bs_dd};
            end
            S_BF_LEN: if (bf_ext[7]) ra_a = bf_ext[4:0];
            S_BF_RD: begin                          // the field's dword
                mem_re = 1'b1; mem_addr = bs_sa; mem_size = 3'd4;
            end
            S_BF_WR: begin                          // insbf: merged dword
                mem_we = 1'b1; mem_addr = bs_sa; mem_size = 3'd4;
                mem_wdata = wb_res_q;
            end
            S_SB_RD: begin                          // sch*bsu: next byte
                mem_re = 1'b1; mem_addr = bs_sa; mem_size = 3'd1;
            end
            S_PUSHM: begin
                ra_a = mask_idx;
                if (dw_cnt == 8'd0 && mask_q != 32'd0) begin
                    mem_we = 1'b1; mem_addr = sp_shadow - 32'd4;
                    mem_size = 3'd4;
                    mem_wdata = (mask_idx == 5'd31) ? psw : rd_a;
                end
            end
            S_POPM: begin
                if (dw_cnt == 8'd0 && mask_q != 32'd0) begin
                    mem_re = 1'b1; mem_addr = sp_shadow;
                    mem_size = (mask_idx == 5'd31) ? 3'd2 : 3'd4;
                end
            end
            default: ;
        endcase
    end

    // Instruction exception entry (NEC manual p.8-7: "detected before the
    // instruction executes and the exception information contains the PC
    // of the instruction causing the fault"; frame p.8-16: exception
    // code | 4, PSW, current PC; codes Table 8-1 p.8-19). Entered as every
    // exception is (p.8-3): EL = 0; EM, TP, AE, TE cleared; ASA set; IE and
    // IS unchanged. len_q is cleared so that S_XCP_P3's "pc + len_q" is
    // the faulting instruction's own address. S_XCP_SBR reads the vector.
    // Call it from S_EXEC or later only, never from S_DECODE: it sets
    // psw_wen, which the register file captures one clk later, and the
    // timing constraints count on exec_q having been still for a step by
    // then (S32.sdc, the V60 block, rule 4).
    task automatic ins_xcp (input logic [2:0] n, input logic [15:0] code);
        xcp_oldpsw <= psw;
        psw_wen <= 1'b1;
        psw_wdata <= (psw & ~32'h2B03_0000) | 32'h8000_0000;   // PSW.ASA
        xcp_code <= {code, 16'd4};
        xcp_parm <= 1'b0; xcp_irq <= 1'b0; xcp_nmi <= 1'b0;
        xcp_zdv <= 1'b0;  xcp_fpx <= 1'b0;
        xcp_ins <= 1'b1;  xcp_ixn <= n;
        len_q <= 6'd0;
        state <= S_XCP_SBR;
    endtask

    // ------------------------------------------------------- FSM (clocked)
    // Where operand 1's states lead. pop (38) comes through them LAST: "POP
    // is a shorter encoding of ... mov.w [sp+], dst" (manual p.7-79), so
    // the word is read and SP stepped first (S_EXEC, S_POP_RD) and the
    // destination's address is formed from the stepped SP: `pop 4[sp]`
    // stores at the old SP + 8 (MAME opPOP does the same). Until
    // 2026-11-11 the address was formed first and it stored at old SP + 4.
    state_e op1_next;
    assign op1_next = (exec_q == 8'd38) ? S_WB
                    : (op2_d == OD_NONE) ? S_EXEC : S_OP2_EA;
    logic [31:0] next_seq_pc;
    assign next_seq_pc = pc + {26'd0, len_q};

    // writeback helper values
    logic       wb_isreg;
    logic [4:0] wb_reg;
    logic [31:0] wb_old;
    assign wb_isreg = wb_to_op1 ? op1_isreg : op2_isreg;
    assign wb_reg   = wb_to_op1 ? op1_reg_q : op2_reg_q;
    assign wb_old   = wb_to_op1 ? op1_val   : op2_val;

    always_ff @(posedge clk) begin
        wen <= 1'b0; psw_wen <= 1'b0; flags_wen <= 1'b0;
        preg_wen <= 1'b0; md_start <= 1'b0; pw_ovr_q <= 1'b0;
        pc_jump <= 1'b0; sp_save <= 1'b0;

        nmi_q <= nmi;
        if (nmi && !nmi_q) nmi_pend <= 1'b1;      // edge latch (any state)

        if (rst) begin
            pc <= 32'hFFFF_FFF0;                  // reset entry (manual
                                                  // Figure 8-6; the bus
                                                  // carries 24 bits of it)
            pc_jump <= 1'b0;
            dw_cnt <= 8'd0;
            dw_ret <= S_WB;
            state <= S_FETCH;
            trap <= 1'b0;
            nmi_q <= 1'b0;
            nmi_pend <= 1'b0;
            nmi_busy <= 1'b0;
            xcp_nmi <= 1'b0;
            xcp_zdv <= 1'b0;
            xcp_fpx <= 1'b0;
            xcp_ins <= 1'b0;
            xcp_parm <= 1'b0;
        end else if (wait_hold) begin
            // bus wait: everything stays exactly as-is (the one-shot
            // strobes wen/psw_wen/... already cleared above)
        end else begin
            unique case (state)
                // ------------------------------------------------ fetch
                S_FETCH: begin
                    if (nmi_pend && !nmi_busy) begin
                        // non-maskable entry: same frame as
                        // an external interrupt, fixed vector slot 2,
                        // PSW.IE ignored; locked out until RETIS
                        nmi_pend <= 1'b0;
                        nmi_busy <= 1'b1;
                        xcp_nmi <= 1'b1;
                        xcp_irq <= 1'b1;
                        xcp_oldpsw <= psw;
                        psw_wen <= 1'b1;
                        psw_wdata <= (psw & ~32'h2B07_0000)
                                   | 32'h8000_0000 | 32'h1000_0000;
                        dw_cnt <= DW_INT - 8'd1; dw_ret <= S_XCP_SBR;
                        state <= S_DWELL;
                    end else if (irq && psw[18]) begin
                        // external interrupt: dispatch instead of executing;
                        // return PC is the interrupted instruction
                        xcp_nmi <= 1'b0;
                        xcp_irq <= 1'b1;
                        xcp_vecq <= irq_vector;
                        xcp_oldpsw <= psw;
                        // EL=0; clear EM,TP,IE,AE,TE; set ASA and IS
                        psw_wen <= 1'b1;
                        psw_wdata <= (psw & ~32'h2B07_0000)
                                   | 32'h8000_0000 | 32'h1000_0000;
                        // interrupt response time (dwell table above)
                        dw_cnt <= DW_INT - 8'd1; dw_ret <= S_XCP_SBR;
                        state <= S_DWELL;
                    end else begin
                        iw <= fetch_bytes;
                        ilen <= f_ilen;   ftype <= f_ftype;
                        s1 <= f_s1;       s2 <= f_s2;
                        am1l <= f_am1l;   am2l <= f_am2l;
                        ldec_valid <= f_valid;
                        am1c <= f_cls1;   am2c <= f_cls2;
                        state <= S_DECODE;
                    end
                end

                S_XCP_SBR: begin
                    // preg mux presents SBR in this state. External IRQs
                    // use the bus-supplied vector: the 315-5385 drives
                    // 0x40 + n during IACK (MAME update_irq_state), so
                    // the table slot is 64 + n, not n. The NMI uses the
                    // FIXED architectural slot 2 (MAME v60_do_irq(2)).
                    // Integer Zero Divide uses SBT slot 21 (+84, Fig. 8-2).
                    xcp_vecaddr <= (preg_rdata & ~32'hFFF)
                                 + (xcp_ins ? ((32'd16 + {29'd0, xcp_ixn}) << 2)
                                    : xcp_zdv ? 32'd84
                                    : xcp_fpx ? 32'd88
                                    : xcp_nmi ? 32'd8
                                    : ((32'd64 + {29'd0, xcp_vecq}) << 2));
                    xcp_zdv <= 1'b0;
                    xcp_fpx <= 1'b0;
                    xcp_ins <= 1'b0;
                    state <= S_XCP_VEC;
                end

                // ----------------------------------------------- decode
                S_DECODE: begin
                    len_q <= ilen; exec_q <= execop; ft_q <= ftype;
                    s1_q <= s1; s2_q <= s2; l1_q <= am1l; l2_q <= am2l;
                    op1_off_q <= dec_op1_off; op2_off_q <= dec_op2_off;
                    op1_m_q <= dec_op1_m;     op2_m_q <= dec_op2_m;
                    op1_isreg <= 1'b0; op2_isreg <= 1'b0;
                    op1_ismem <= 1'b0; op2_ismem <= 1'b0;
                    bf_done <= 1'b0;
                    xcp_dq <= 1'b0;
                    if (execop == 8'hFF) begin
                        // an opcode with no instruction assigned (the
                        // tables' UNHANDLED entries): Reserved
                        // Instruction, exception #16, code 1000h (manual
                        // p.8-7 "Reserved Opcode"). Until 2026-11-21 the
                        // core stopped here as it does just below. The
                        // exception is raised from S_EXEC, one step on,
                        // not here: ins_xcp writes the PSW, and S32.sdc
                        // (the V60 block, rule 4) gives exec_q two
                        // periods into the register file because no
                        // strobe of the file is set in the step exec_q
                        // loads. Keep it so.
                        xcp_dq <= 1'b1; xcp_dn <= 2'd0;
                        state <= S_EXEC;
                    end else if (is_privop(execop, b0)
                                 && psw[25:24] != 2'd0) begin
                        // a privileged instruction at a level other than
                        // 0: Privileged Instruction, raised from S_EXEC
                        // as the reserved one is (no register-file
                        // strobe in this step) and with the operands
                        // left unevaluated (is_privop).
                        xcp_dq <= 1'b1; xcp_dn <= 2'd1;
                        state <= S_EXEC;
                    end else if (execop == 8'hFD) begin
                        // an instruction the chip has and this core does
                        // not: stop, loudly
                        trap <= 1'b1; trap_op <= execop; state <= S_TRAP;
                    end else if (dec_rsv || dec_ill) begin
                        // Reserved / Illegal Addressing Mode (dec_rsv
                        // above), raised from S_EXEC like the two before
                        xcp_dq <= 1'b1;
                        xcp_dn <= dec_rsv ? 2'd2 : 2'd3;
                        state <= S_EXEC;
                    end else if (!ldec_valid) begin
                        // an operand the length decoder cannot size and
                        // the test above did not class: none is known
                        // (every am_len 0 is a reserved mode or the
                        // doubleword immediate the tables rule out)
                        trap <= 1'b1; trap_op <= execop; state <= S_TRAP;
                    end else if (execop == 8'd39 || execop == 8'd40) begin
                        state <= S_OP1_EA;          // pushm/popm: mask op
                    end else if (execop == 8'd38) begin
                        state <= S_EXEC;            // pop: the stack first
                    end else if (ftype <= 4'd1 || ftype == 4'd3 ||
                                 ftype >= 4'd8) begin
                        state <= S_OP1_EA;
                    end else begin
                        state <= S_EXEC;            // F4/F5/F6
                    end
                end

                // ------------------------------------------- operand 1
                S_OP1_EA: begin
                    unique case (op1_d)
                        OD_REG: begin
                            // register field: value through port B
                            op1_val <= rd_b;
                            op1_isreg <= 1'b1; op1_reg_q <= op1_regf;
                            state <= op1_next;
                        end
                        default: begin              // OD_AM
                            unique case (ea_kind)
                                3'd1: begin         // register direct
                                    op1_val <= rd_b;
                                    op1_isreg <= 1'b1;
                                    op1_reg_q <= ea_regsel;
                                    state <= op1_next;
                                end
                                3'd2: begin         // immediate
                                    op1_val <= am_imm(ea_bytes, s1_q);
                                    state <= op1_next;
                                end
                                3'd0: begin         // memory
                                    op1_ea_q <= ea_out; op1_ismem <= 1'b1;
                                    bs_off1 <= ea_bitoff;
                                    if (ea_wen) begin
                                        wen <= 1'b1; waddr <= ea_regsel;
                                        wdata <= ea_wb;
                                    end
                                    state <= op1_addr_only
                                        ? (op1_next)
                                        : S_OP1_RD;
                                end
                                3'd3: state <= S_OP1_DEF;
                                default: begin
                                    trap <= 1'b1; trap_op <= 8'hF0;
                                    state <= S_TRAP;
                                end
                            endcase
                        end
                    endcase
                end
                S_OP1_DEF: begin
                    // bit mode: the second displacement (or the index, via
                    // ea_bitoff) is a bit offset from the fetched pointer
                    op1_ea_q <= mem_rdata + ea_defidx +
                        ((def_has_d2(ea_bytes, op1_m) && !bit_op1)
                            ? def_disp2(ea_bytes) : 32'd0);
                    bs_off1 <= def_has_d2(ea_bytes, op1_m) ? def_disp2(ea_bytes)
                                                           : ea_bitoff;
                    op1_ismem <= 1'b1;
                    state <= op1_addr_only
                        ? (op1_next)
                        : S_OP1_RD;
                end
                S_OP1_RD: begin
                    op1_val <= mem_rdata;
                    state <= op1_next;
                end

                // ------------------------------------------- operand 2
                S_OP2_EA: begin
                    unique case (op2_d)
                        OD_REG: begin
                            op2_val <= rd_b;
                            op2_isreg <= 1'b1; op2_reg_q <= op2_regf;
                            state <= S_EXEC;
                        end
                        default: begin
                            unique case (ea_kind)
                                3'd1: begin
                                    op2_val <= rd_b;
                                    op2_isreg <= 1'b1;
                                    op2_reg_q <= ea_regsel;
                                    state <= S_EXEC;
                                end
                                3'd2: begin         // imm as dst: ldpr idx
                                    op2_val <= am_imm(ea_bytes, s2_q);
                                    state <= S_EXEC;
                                end
                                3'd0: begin
                                    op2_ea_q <= ea_out; op2_ismem <= 1'b1;
                                    bs_off2 <= ea_bitoff;
                                    if (ea_wen) begin
                                        wen <= 1'b1; waddr <= ea_regsel;
                                        wdata <= ea_wb;
                                    end
                                    state <= op2_need_val ? S_OP2_RD : S_EXEC;
                                end
                                3'd3: state <= S_OP2_DEF;
                                default: begin
                                    trap <= 1'b1; trap_op <= 8'hF1;
                                    state <= S_TRAP;
                                end
                            endcase
                        end
                    endcase
                end
                S_OP2_DEF: begin
                    op2_ea_q <= mem_rdata + ea_defidx +
                        ((def_has_d2(ea_bytes, op2_m) && !bit_op2)
                            ? def_disp2(ea_bytes) : 32'd0);
                    bs_off2 <= def_has_d2(ea_bytes, op2_m) ? def_disp2(ea_bytes)
                                                           : ea_bitoff;
                    op2_ismem <= 1'b1;
                    state <= op2_need_val ? S_OP2_RD : S_EXEC;
                end
                S_OP2_RD: begin
                    op2_val <= mem_rdata;
                    state <= S_EXEC;
                end

                // --------------------------------------------- execute
                S_EXEC: begin
                    if (xcp_dq) begin
                        // an instruction exception decided in S_DECODE,
                        // which came straight here: #16 + n, code
                        // 1000h + 100h * n (Table 8-1 p.8-19)
                        ins_xcp({1'b0, xcp_dn}, {6'b000100, xcp_dn, 8'h00});
                    end else if (idf_exec) begin
                        ins_xcp(3'd4, 16'h1400);    // Illegal Data Field
                    end else if (is_bcc) begin
                        pc <= cond(b0[3:0], psw[3:0])
                            ? pc + disp_f4 : next_seq_pc;
                        pc_jump <= cond(b0[3:0], psw[3:0]);
                        state <= S_FETCH;
                    end else if (is_dbcc) begin
                        wen <= 1'b1; waddr <= b1[4:0];
                        wdata <= rd_a - 32'd1;
                        pc <= ((rd_a - 32'd1 != 32'd0) &&
                               cond(exec_q[3:0], psw[3:0]))
                            ? pc + disp_f6 : next_seq_pc;
                        pc_jump <= (rd_a - 32'd1 != 32'd0) &&
                                   cond(exec_q[3:0], psw[3:0]);
                        state <= S_FETCH;
                    end else if (exec_q == 8'h31) begin   // tb
                        pc <= (rd_a == 32'd0) ? pc + disp_f6 : next_seq_pc;
                        pc_jump <= (rd_a == 32'd0);
                        state <= S_FETCH;
                    end else begin
                        unique case (exec_q)
                            8'd14, 8'd15, 8'd16, 8'd17,
                            8'd56, 8'd57: begin     // mul/div + rem/remu
                                md_start <= 1'b1; state <= S_MD_WAIT;
                                dw_cnt <= md_steps(md_op[4:1] == 4'd7,
                                                   exec_width) - 8'd1;
                            end
                            8'd54, 8'd60, 8'd80, 8'd81: begin
                                // divux / divx / mulx / mulux: a word
                                // multiplier or divisor, timed as one
                                dw_cnt <= md_steps(is_mlx_op, 2'd2) - 8'd1;
                                if (!op2_isreg)     // memory form: pair in
                                    state <= S_DVX_RD;  // memory (low read
                                                        // issued comb)
                                else begin
                                    md_start <= 1'b1; state <= S_MD_WAIT;
                                end
                            end
                            8'd24: begin            // bsr (disp16)
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a - 32'd4;
                                pc <= pc + disp_f4; pc_jump <= 1'b1;
                                state <= S_FETCH;
                            end
                            8'd25: begin            // jmp
                                pc <= op1_ea_q; pc_jump <= 1'b1;
                                state <= S_FETCH;
                            end
                            8'd26: begin            // jsr
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a - 32'd4;
                                pc <= op1_ea_q; pc_jump <= 1'b1;
                                state <= S_FETCH;
                            end
                            8'd27: begin            // rsr
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a + 32'd4;
                                state <= S_POP_RD;  // consume PC next cycle
                            end
                            8'd28: begin            // nop
                                pc <= next_seq_pc; state <= S_FETCH;
                            end
                            8'd84: begin            // mov.d (manual p.7-54)
                                // The low half travels in op1_val, the
                                // high half in op2_val (free: the
                                // destination is write-only). Register
                                // source: Rn is in op1_val already and
                                // Rn+1 is on port A. Memory source: the
                                // low dword's read is issued here.
                                if (op1_ismem)
                                    state <= S_MOVD_RD;
                                else begin
                                    op2_val <= op1_isreg ? rd_a : 32'd0;
                                    state <= S_MOVD_W1;
                                end
                            end
                            8'd29: begin            // ldpr
                                preg_wdata <= op1_val;
                                preg_wen <= 1'b1;
                                pc <= next_seq_pc; state <= S_FETCH;
                            end
                            8'd30: begin            // stpr: route via WB
                                wb_res_q <= preg_rdata;
                                state <= S_WB;
                            end
                            8'd37: begin            // push (mem write comb)
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a - 32'd4;
                                pc <= next_seq_pc; state <= S_FETCH;
                            end
                            8'd38: begin            // pop: read issued comb
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a + 32'd4;
                                state <= S_POP_RD;
                            end
                            8'd39: begin            // pushm
                                mask_q <= op1_val;
                                sp_shadow <= rd_a;  // SP
                                dw_cnt <= DW_PUSHM0;
                                state <= S_PUSHM;
                            end
                            8'd40: begin            // popm
                                mask_q <= op1_val;
                                sp_shadow <= rd_a;
                                dw_cnt <= DW_POPM0;
                                state <= S_POPM;
                            end
                            8'd41: begin            // xch: two writebacks
                                wb_res_q <= op1_val;
                                state <= S_WB;
                            end
                            8'd43: begin            // updpsw.h/.w
                                // width from the opcode byte (4A = .h),
                                // not the size fields (both are word)
                                psw_wen <= 1'b1;
                                psw_wdata <= (psw & ~(op2_val & pswm2(b0)))
                                    | (op1_val & op2_val & pswm2(b0));
                                pc <= next_seq_pc; state <= S_FETCH;
                            end
                            8'd50, 8'd51, 8'd52, 8'd55, 8'd61, 8'd62,
                            8'd64, 8'd93, 8'd117, 8'd118, 8'd119,
                            8'd120: begin
                                // movcu/movcd/skpcu/schcu — schcu (55) is
                                // the skip scan with inverted match
                                // polarity (stop on ==, not !=); identical
                                // operand form and R27/R28/Z contract
                                // (MAME opSEARCHUB/UH, op7a.hxx:437).
                                // cmpc (61) walks both strings upward like
                                // movcu, reading instead of writing the dst
                                // (mode 3, S_STR_RD2/S_STR_CMP).
                                // movcfu (62) is movcu plus a fill phase:
                                // mode 0 with str_fill (S_STR_FILL).
                                // skpcd (64) is skpcu scanning from the
                                // tail (str_down; see S_STR_END1/END2).
                                // schcd (93, manual p.7-96 SCHC: "from the
                                // tail in the address decrement mode") is
                                // both: schcu's polarity on skpcd's order.
                                // The forms with R26 (2026-11-23, no game
                                // runs one; OPEN-QUESTIONS Q68):
                                // movcs (117, MOVCS p.7-58) is movcu that
                                // stops behind the stop character;
                                // movcfd (118, MOVCF p.7-57) is movcd plus
                                // the fill phase;
                                // cmpcf (119, CMPCF p.7-25) is cmpc to the
                                // end of the LONGER string, the fill
                                // character standing in for the shorter;
                                // cmpcs (120, CMPCS p.7-26) is cmpc that
                                // also stops at the stop character.
                                str_mode <= (exec_q == 8'd50 ||
                                             exec_q == 8'd62 ||
                                             exec_q == 8'd117) ? 2'd0
                                          : (exec_q == 8'd51 ||
                                             exec_q == 8'd118) ? 2'd1
                                          : (exec_q == 8'd61 ||
                                             exec_q == 8'd119 ||
                                             exec_q == 8'd120) ? 2'd3 : 2'd2;
                                str_stop <= (exec_q == 8'd117 ||
                                             exec_q == 8'd120);
                                str_search <= (exec_q == 8'd55 ||
                                               exec_q == 8'd93);
                                str_down <= (exec_q == 8'd64 ||
                                             exec_q == 8'd93);
                                str_fill <= (exec_q == 8'd62 ||
                                             exec_q == 8'd118 ||
                                             exec_q == 8'd119);
                                str_base1 <= op1_ea_q;
                                str_base2 <= op2_ea_q;
                                str_elem <= (s2_q == 2'd1) ? 32'd2 : 32'd1;
                                str_i <= 32'd0;
                                state <= S_STR_LEN1;
                                if (exec_q == 8'd50 || exec_q == 8'd51 ||
                                    exec_q == 8'd62 || exec_q == 8'd117 ||
                                    exec_q == 8'd118) begin
                                    // copies: NEC's set-up clocks (dwell
                                    // table at the state declaration)
                                    dw_cnt <= DW_MOVC - 8'd1;
                                    dw_ret <= S_STR_LEN1;
                                    state <= S_DWELL;
                                end
                            end
                            8'd53: begin            // trap cc:vector
                                // cc 11 is "never" in the TRAP condition
                                // table (unlike Bcc, where 0xB is unused)
                                if (op1_val[7:4] != 4'hB &&
                                    cond(op1_val[7:4], psw[3:0])) begin
                                    // exception entry (NEC manual p.8-3):
                                    // EL=0, clear EM,TP,AE,TE; IE and IS
                                    // UNCHANGED — "exception: PSW.IE
                                    // unchanged", and software traps are an
                                    // exception class (p.8-4). MAME's
                                    // update_psw_for_exception also clears
                                    // IE; the manual is followed, as for
                                    // CHLVL and Zero Divide
                                    // (docs/OPEN-QUESTIONS.md Q52, 2026-11-04)
                                    xcp_oldpsw <= psw;
                                    psw_wen <= 1'b1;
                                    psw_wdata <= (psw & ~32'h2B03_0000)
                                               | 32'h8000_0000;   // PSW.ASA
                                    xcp_vecaddr <= (preg_rdata & ~32'hFFF)
                                        + ((32'd48 + {28'd0, op1_val[3:0]}) << 2);
                                    // exception code word: (0x3000+0x100*n)<<16 | 4
                                    xcp_code <= {4'h3, op1_val[3:0], 8'd0, 16'd4};
                                    xcp_irq <= 1'b0;
                                    state <= S_XCP_VEC;
                                end else begin
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end
                            end
                            8'd77: begin                // chlvl
                                // NEC manual CHLVL p.7-18, change-level
                                // exceptions p.8-11, exception processing
                                // p.8-3. The new level must be 0-3 and not
                                // less privileged than the current one,
                                // else Illegal Data Field (#20, code
                                // 1400h; ins_xcp). Until 2026-11-21 the
                                // core stopped there (S_TRAP, op F2).
                                if (op1_val[7:0] > 8'd3 ||
                                    op1_val[1:0] > psw[25:24]) begin
                                    ins_xcp(3'd4, 16'h1400);    // Illegal Data Field
                                end else begin
                                    // EL <- level; EM, TP, AE, TE cleared;
                                    // ASA set; IE and IS UNCHANGED (p.8-3:
                                    // only interrupts clear IE, and an
                                    // exception taken on the interrupt
                                    // stack stays on it, Note 4). So the
                                    // frame lands on L<level>SP, or on the
                                    // ISP when IS is set. MAME's
                                    // update_psw_for_exception also clears
                                    // IE here; the manual is followed
                                    // (docs/OPEN-QUESTIONS.md Q52).
                                    xcp_oldpsw <= psw;
                                    psw_wen <= 1'b1;
                                    psw_wdata <= (psw & ~32'h2B03_0000)
                                               | {6'd0, op1_val[1:0], 24'd0}
                                               | 32'h8000_0000;   // PSW.ASA
                                    xcp_vecaddr <= (preg_rdata & ~32'hFFF)
                                        + ((32'd24 + {30'd0, op1_val[1:0]}) << 2);
                                    // code word (0x1800 + 0x100*level)<<16,
                                    // parameter count 8 (Table 8-1, p.8-17)
                                    xcp_code <= {6'b000110, op1_val[1:0],
                                                 8'd0, 16'd8};
                                    // the arg, zero-extended to a word
                                    xcp_parm <= 1'b1;
                                    xcp_parw <= {24'd0, op2_val[7:0]};
                                    xcp_irq <= 1'b0;
                                    state <= S_XCP_VEC;
                                end
                            end
                            8'd78: begin                // ldtask
                                // list = op1, TCB pointer = op2 (a value:
                                // "TCBptr.w.r", p.7-53). TR <- pointer;
                                // PSW.IS cleared, so L0SP (or the EL's
                                // stack) is the stack again ("if the
                                // current context is using the interrupt
                                // stack, L0SP will become the new stack
                                // pointer"); then TKCW, the SPSI stacks and
                                // the listed registers are loaded.
                                psw_wen <= 1'b1;
                                psw_wdata <= psw & ~32'h1000_0000;
                                preg_wen <= 1'b1; preg_wdata <= op2_val;
                                pw_ovr_q <= 1'b1; pw_sel_q <= 5'd6;    // TR
                                tk_mask <= {op1_val[30:0], sycw[11:8], 1'b1};
                                tk_idx <= 6'd0; tk_ptr <= op2_val;
                                dw_cnt <= DW_LDT0;
                                state <= S_TK_RD;
                            end
                            8'd79: begin                // sttask
                                // Saves the context to the TCB at TR
                                // (preg port: TR in this state). "The ISP
                                // becomes the current stack pointer during
                                // the execution of the STTASK instruction"
                                // (p.7-104): PSW.IS is set, and stays set
                                // until the ldtask that follows clears it
                                // (MAME opSTTASK does the same).
                                psw_wen <= 1'b1;
                                psw_wdata <= psw | 32'h1000_0000;
                                sp_save <= 1'b1;    // SP -> its register
                                tk_mask <= {op1_val[30:0], sycw[11:8], 1'b1};
                                tk_idx <= 6'd0; tk_ptr <= preg_rdata;
                                dw_cnt <= DW_STT0;
                                state <= S_TK_WR;
                            end
                            8'd82: begin                // getpsw
                                // dest.w <- PSW (NEC V60 manual p.7-46;
                                // MAME opGETPSW / v60ReadPSW). psw[3:0]
                                // already holds Z/S/OV/CY in MAME's bit
                                // order, so the register is the value.
                                // Flags unchanged. Spider-Man 072AFE.
                                wb_res_q <= psw;
                                state <= S_WB;
                            end
                            8'd46: begin                // retis
                                nmi_busy <= 1'b0;       // NMI window
                                state <= S_RETIS1;      // reopens
                            end
                            8'd92: begin                // retiu
                                // Return from Interrupt (User), manual
                                // p.7-88: retis's operation (PC, PSW popped,
                                // SP += count) without its privilege. The
                                // manual names RETIS as what ends an NMI
                                // handler (p.8-26), so the NMI window is
                                // left as it is. The Illegal Data Field test
                                // (EL != 0 with IS set, or a return to a
                                // more privileged level) is made on the
                                // popped PSW in S_RETIS2; the asynchronous
                                // traps are not modelled, as for retis.
                                state <= S_RETIS1;
                            end
                            8'd86: begin                // dispose
                                // SP <- FP; FP <- [SP+] (manual p.7-35). The
                                // word at FP is being read (comb, port A =
                                // FP); SP takes FP + 4 now and FP the word
                                // in S_POP_RD.
                                wen <= 1'b1; waddr <= 5'd31;
                                wdata <= rd_a + 32'd4;
                                state <= S_POP_RD;
                            end
                            8'd87: begin                // prepare
                                // tmp <- num; [-SP] <- FP (comb, port B =
                                // FP); FP <- SP; SP <- SP - tmp (manual
                                // p.7-81). num was read before the push, so
                                // an operand through SP or FP sees the old
                                // registers (MAME opPREPARE likewise). One
                                // write port: SP follows in S_RET3.
                                wen <= 1'b1; waddr <= 5'd30;
                                wdata <= rd_a - 32'd4;
                                state <= S_RET3;
                            end
                            8'd88, 8'd89: begin         // brkv / trapfl
                                // brkv (manual p.7-13): "The OV flag is
                                // tested and if set, an Integer Overflow
                                // Exception occurs", #21, code 1501h.
                                // trapfl (p.7-115): the same test on
                                // TKCW[8:4] & PSW[12:8], a floating point
                                // exception, #22. Its codes are 1601h
                                // precision, 1602h underflow, 1604h
                                // overflow, 1608h zero divide, 1610h invalid
                                // operation (Table 8-1), the bit order of
                                // the PSW flags FPR/FUD/FOV/FZD/FIV, so the
                                // low byte is taken to be the flags that
                                // fired (an inference when more than one
                                // does). Both frames are the arithmetic
                                // exceptions' (p.8-17): current PC, code|8,
                                // PSW, next PC, entered as Zero Divide is
                                // (S_MD_WAIT). MAME's brkv takes the
                                // exception whatever OV is and writes a
                                // count of 4; its trapfl is a fatalerror.
                                if ((exec_q == 8'd88) ? psw[2]
                                        : ((tkcw_fpt & psw[12:8]) != 5'd0)) begin
                                    xcp_oldpsw <= psw;
                                    psw_wen <= 1'b1;
                                    psw_wdata <= (psw & ~32'h2B03_0000)
                                               | 32'h8000_0000;   // PSW.ASA
                                    xcp_code <= (exec_q == 8'd88)
                                        ? {16'h1501, 16'd8}
                                        : {8'h16, 3'd0, tkcw_fpt & psw[12:8],
                                           16'd8};
                                    xcp_parm <= 1'b1;
                                    xcp_parw <= pc;
                                    xcp_irq <= 1'b0;
                                    xcp_nmi <= 1'b0;
                                    xcp_zdv <= (exec_q == 8'd88);
                                    xcp_fpx <= (exec_q == 8'd89);
                                    state <= S_XCP_SBR;
                                end else begin
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end
                            end
                            8'd116: begin               // clrtlb / clrtlba
                                // Clear TLB Entry (manual p.7-20) and Clear
                                // All TLB Entries (p.7-21): a translation
                                // buffer entry, or all of them, is marked
                                // invalid; no flag, register or memory
                                // changes, and both "can be executed in
                                // either the real or the virtual address
                                // mode". The core has no virtual mode, so
                                // there is no buffer for the instruction to
                                // act on and nothing that could observe one:
                                // it does nothing. MAME skips both too.
                                // Privileged (is_privop; the test is at
                                // the head of S_EXEC).
                                pc <= next_seq_pc; state <= S_FETCH;
                            end
                            8'd112, 8'd113: begin       // in / out
                                // IN (manual p.7-47): dst <- port. OUT
                                // (p.7-78): port <- src. The port operand
                                // is an address in the I/O space ("I/O
                                // space accesses are always generated by
                                // the execution of the privileged IN and
                                // OUT instructions", p.4-10); MAME takes it
                                // the same way (ReadAMAddress). The access
                                // goes out with mem_io set, and the bus
                                // unit answers it: this board decodes no
                                // I/O cycle (s32tech "V60 details": "The
                                // I/O ports are not used. Reading any I/O
                                // port returns $FF"). Flags unchanged.
                                // The manual prints opcodes 21/23/25 on
                                // both pages; IN is 20/22/24, the even
                                // code of each pair (MAME's table, and the
                                // uPD70632 data sheet's: IN ends in 0, OUT
                                // in 1).
                                // Privileged (is_privop; the test is at
                                // the head of S_EXEC). A register
                                // or immediate port is marked X in both
                                // pages' addressing tables: Illegal
                                // Addressing Mode, decided in S_DECODE
                                // (dec_ill) like every other X.
                                if (exec_q == 8'd112)
                                    state <= S_POP_RD;  // the data, then S_WB
                                else begin
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end
                            end
                            8'd108: begin               // chkar/chkaw/chkae
                                // Check Access Permission (manual p.7-17):
                                // "When executed in the real mode, the Z
                                // flag will be set and the CY and S flags
                                // cleared." Real mode is all this core
                                // models (no MMU), so that is the whole
                                // instruction; OV is not mentioned and
                                // stays. MAME's opCHKAR/W/E write the same
                                // flags. A level outside 0-3, or one more
                                // privileged than the current level, is an
                                // Illegal Data Field exception (#20), as
                                // for chlvl.
                                if (op2_val[7:0] > 8'd3 ||
                                    op2_val[1:0] < psw[25:24]) begin
                                    ins_xcp(3'd4, 16'h1400);    // Illegal Data Field
                                end else begin
                                    flags_wen <= 1'b1;
                                    flags_wdata <= {1'b0, psw[2], 1'b0, 1'b1};
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end
                            end
                            8'd91: begin                // caxi
                                // Compare and Exchange Interlocked (manual
                                // p.7-16): flags <- dst - Rn; if equal
                                // dst <- R28, else Rn <- dst. Format I with
                                // the direction field zero only; the other
                                // encodings are an exception the core does
                                // not model, so they stop it (S_TRAP, op
                                // F3). The bus lock has no one to hold off
                                // on this board (s32tech: TASI and CAXI work
                                // on the shared RAM "without any side
                                // effects"). MAME has no caxi.
                                // (the table decodes 4C as Format I
                                // whatever b1[7] is, so the Format II
                                // bit is tested here)
                                if (b1[7] || b1[5]) begin
                                    trap <= 1'b1; trap_op <= 8'hF3;
                                    state <= S_TRAP;
                                end else begin
                                    flags_wen <= 1'b1; flags_wdata <= alu_fo;
                                    if (alu_fo[0]) begin
                                        wb_res_q <= rd_a;       // R28
                                        state <= S_WB;
                                    end else begin
                                        wen <= 1'b1; waddr <= op1_reg_q;
                                        wdata <= op2_val;
                                        pc <= next_seq_pc; state <= S_FETCH;
                                    end
                                end
                            end
                            8'd45: begin                // ret: [SP] read comb;
                                state <= S_RETIS1;      // shares retis's pops,
                            end                         // AP in place of PSW
                            8'd63: begin
                                // call (NEC V60 manual p.7-15; MAME opCALL):
                                // [-SP] <- AP (write comb), AP <- EA(arg),
                                // then S_CALL2 pushes next PC and jumps.
                                // Arabian Fight, PC FFCB19.
                                wen <= 1'b1; waddr <= 5'd29;
                                wdata <= op2_ea_q;
                                state <= S_CALL2;
                            end
                            8'd65, 8'd66,
                            8'd94, 8'd95, 8'd96, 8'd97, 8'd98, 8'd99,
                            8'd100, 8'd101, 8'd102, 8'd103, 8'd104,
                            8'd105, 8'd106, 8'd107: begin
                                // movbsu / movbsd (NEC V60 manual p.7-55,
                                // MOVBS): copy blen bits from bsrc to bdst,
                                // upward or downward; CY/OV/S/Z unchanged.
                                // SegaSonic runs movbsd in its attract demo
                                // (sonic 098FCE, sonicp 0897C0).
                                // The logic instructions' pages (NOTBS
                                // p.7-74, ANDBS p.7-9, ANDNBS p.7-10, ORBS
                                // p.7-76, ORNBS p.7-77, XORBS p.7-121,
                                // XORNBS p.7-122) are MOVBS's word for word
                                // but for the operation: the same strings,
                                // directions, R28/R27 and unchanged flags.
                                // No game runs one and MAME has none.
                                bs_down <= is_bsl ? exec_q[0]
                                                  : (exec_q == 8'd66);
                                bs_op <= is_bsl ? 3'((exec_q - 8'd92) >> 1)
                                                : 3'd0;
                                state <= S_BS_LEN;
                            end
                            8'd109, 8'd110, 8'd111: begin
                                // cmpbfs / cmpbfz / cmpbfl (manual p.7-23):
                                // "The designated bit field is extracted
                                // using the specified mode and compared to
                                // the source operand ... by subtracting the
                                // bit field data from the word length
                                // source operand"; a length of zero
                                // subtracts zero. Two passes through this
                                // state: the first starts the extraction
                                // (S_BF_LEN, with extbf's wait: the
                                // instruction is of its kind and has no row
                                // of its own, Q39); S_BF_CAP then puts the
                                // field in op1_val and comes back, and the
                                // ALU's compare (a = src, b = field) gives
                                // the flags. MAME has no cmpbf.
                                if (bf_done) begin
                                    flags_wen <= 1'b1; flags_wdata <= alu_fo;
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end else begin
                                    dw_cnt <= DW_EXTBF - 8'd1;
                                    dw_ret <= S_BF_LEN;
                                    state <= S_DWELL;
                                end
                            end
                            8'd67, 8'd68, 8'd69, 8'd70, 8'd71,
                            8'd72, 8'd73, 8'd121, 8'd122: begin
                                // extbf* / insbf* / sch*bsu (Rad Mobile's
                                // bit-stream decompressor): S_BF_LEN reads
                                // blen, then the field or the search.
                                // The field ops first wait the clocks
                                // NEC's EXTBFZ / INSBFL rows have beyond
                                // their bus cycles (dwell table); the
                                // searches have no row.
                                state <= S_BF_LEN;
                                if (!is_sb) begin
                                    dw_cnt <= (is_bf_ins ? DW_INSBF
                                                         : DW_EXTBF) - 8'd1;
                                    dw_ret <= S_BF_LEN;
                                    state <= S_DWELL;
                                end
                            end
                            8'd44: begin                // halt
                                // NEC manual p.7-46: "The processor halts
                                // and waits for an interrupt. Following the
                                // execution of the interrupt handler,
                                // program execution will continue with the
                                // instruction following the HALT." So PC
                                // moves past the halt now and S_HALT waits;
                                // S_FETCH then takes the interrupt with that
                                // PC as the return address. HALT is
                                // privileged (is_privop; the test is at
                                // the head of S_EXEC). MAME skips
                                // halt ("It should wait for an interrupt").
                                // Reached on these boards through the
                                // games' exception vectors, which point at
                                // runs of halt bytes (ga2 SBR 100000 ->
                                // 1007B8, spidman 9F000 -> 9F6BC):
                                // docs/spidman-bringup.md section 4.5.
                                pc <= next_seq_pc;
                                state <= S_HALT;
                            end
                            8'd83: begin                // brk
                                // Breakpoint trap, exception #13 (NEC manual
                                // p.7-12; Fig. 8-2 slot 13 = SBR+52; code
                                // 0D00h, Table 8-1; frame p.8-16 "Exception
                                // Code|4, PSW, PC"). Entry as TRAP (p.8-3):
                                // EL=0, EM/TP/AE/TE cleared, ASA set, IE and
                                // IS unchanged. Which PC: NextPC, the
                                // address after the 1-byte BRK (len_q is
                                // kept, so S_XCP_P3 writes pc + 1). The
                                // instruction page (p.7-12) says NextPC;
                                // the exception chapter (p.8-10, p.8-16
                                // "PC (Current PC)") says the BRK's own
                                // address. HP's 70632 emulator guide
                                // 64758-97004 p.2-23, describing the real
                                // V70 in its probe executing BRK: "push the
                                // next PC, PSW and a word of exception code
                                // to stack" (p.4-15: "as the same as the
                                // 70632 microprocessor does"). Two sources,
                                // one from the silicon, so NextPC.
                                // docs/OPEN-QUESTIONS.md Q66. MAME skips brk
                                // (its commented-out code pushes PC+1 too).
                                xcp_oldpsw <= psw;
                                psw_wen <= 1'b1;
                                psw_wdata <= (psw & ~32'h2B03_0000)
                                           | 32'h8000_0000;   // PSW.ASA
                                xcp_vecaddr <= (preg_rdata & ~32'hFFF)
                                             + 32'd52;
                                xcp_code <= {16'h0D00, 16'd4};
                                xcp_irq <= 1'b0;
                                state <= S_XCP_VEC;
                            end
                            default: begin          // datapath + mov family
                                if (exec_setflags) begin
                                    flags_wen <= 1'b1;
                                    flags_wdata <= exec_flags;
                                end
                                if (exec_wb) begin
                                    wb_res_q <= exec_res;
                                    state <= S_WB;
                                    if (exec_q == 8'd11) begin  // sha
                                        dw_cnt <= DW_SHA - 8'd1;
                                        dw_ret <= S_WB;
                                        state <= S_DWELL;
                                    end
                                end else begin
                                    pc <= next_seq_pc; state <= S_FETCH;
                                end
                            end
                        endcase
                    end
                end

                S_MOVD_RD: begin                    // low in, high read issued
                    op1_val <= mem_rdata;
                    state <= S_MOVD_RD2;
                end
                S_MOVD_RD2: begin
                    op2_val <= mem_rdata;
                    state <= S_MOVD_W1;
                end
                S_MOVD_W1: begin                    // dst low: Rn or [EA]
                    if (op2_isreg) begin
                        wen <= 1'b1; waddr <= op2_reg_q; wdata <= op1_val;
                    end
                    state <= S_MOVD_W2;
                end
                S_MOVD_W2: begin                    // dst high: Rn+1 or [EA+4]
                    if (op2_isreg) begin
                        wen <= 1'b1; waddr <= op2_reg_q + 5'd1;
                        wdata <= op2_val;
                    end
                    pc <= next_seq_pc; state <= S_FETCH;
                end
                S_DVX_RD: begin                     // divux mem: consume low
                    op2_val <= mem_rdata;           // dword (muldiv 'a');
                    md_start <= 1'b1;               // high read in flight
                    state <= S_MD_WAIT;
                end
                S_MD_WAIT: begin
                    // Wait on the busy LEVEL, not the one-cycle done pulse:
                    // u_md runs on every clk while this FSM is held between
                    // cen16 steps, so the pulse can fall entirely inside a
                    // held cycle and be missed, leaving the core stuck here.
                    // !md_start covers the one cycle before busy rises; the
                    // result and flags stay registered in u_md until the
                    // next start. The state lasts at least md_steps (dw_cnt,
                    // loaded in S_EXEC): the unit is done long before the
                    // real execution unit would be. A zero divisor leaves at
                    // once (its clocks are unknown, Q3).
                    if (dw_cnt != 8'd0) dw_cnt <= dw_cnt - 8'd1;
                    if (!md_busy && !md_start && md_zdiv) begin
                        // Integer Zero Divide, exception #21 (NEC manual
                        // p.8-8, frame p.8-17, code 1500h Table 8-1). The
                        // unit has set OV and left the destination alone, so
                        // nothing is written back. Entry as every exception
                        // (p.8-3): EL=0; EM, TP, AE, TE cleared; ASA set; IE
                        // and IS UNCHANGED (Note 4: a handler entered on the
                        // interrupt stack stays on it) — the same rule as
                        // CHLVL (Q52). Frame from the top: current PC
                        // (parameter), code|8, PSW (with the new OV), next PC
                        // ("Abort/Continue"). MAME takes no trap at all
                        // (docs/OPEN-QUESTIONS.md Q3).
                        xcp_oldpsw <= {psw[31:4], md_fo};
                        psw_wen <= 1'b1;
                        psw_wdata <= ({psw[31:4], md_fo} & ~32'h2B03_0000)
                                   | 32'h8000_0000;          // PSW.ASA
                        xcp_code <= {16'h1500, 16'd8};
                        xcp_parm <= 1'b1;
                        xcp_parw <= pc;
                        xcp_irq <= 1'b0;
                        xcp_nmi <= 1'b0;
                        xcp_zdv <= 1'b1;
                        state <= S_XCP_SBR;
`ifndef SYNTHESIS
                        $display("V60 ZERO DIVIDE pc=%06x op=%0d t=%0t",
                                 pc[23:0], exec_q, $time);
`endif
                    end else if (!md_busy && !md_start && dw_cnt == 8'd0) begin
                        flags_wen <= 1'b1; flags_wdata <= md_fo;
                        if (is_pair_op) begin
                            if (op2_isreg) begin
                                wen <= 1'b1; waddr <= op2_reg_q;
                                wdata <= md_res;    // quotient/low -> Rn
                            end
                            dvx_ph <= 1'b0;
                            state <= S_DVX_WB;
                        end else begin
                            wb_res_q <= md_res;
                            state <= S_WB;
                        end
                    end
                end
                S_DVX_WB: begin
                    if (op2_isreg) begin
                        wen <= 1'b1; waddr <= op2_reg_q + 5'd1;
                        wdata <= md_rem;            // remainder -> Rn+1
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else if (!dvx_ph)           // mem: quotient write
                        dvx_ph <= 1'b1;             // this cycle (comb),
                    else begin                      // remainder next
                        dvx_ph <= 1'b0;
                        pc <= next_seq_pc; state <= S_FETCH;
                    end
                end

                S_RETIS1: begin                     // consume popped PC
                    pc <= mem_rdata; pc_jump <= 1'b1;
                    // retiu's own address, should the popped PSW be
                    // refused (F3: there is no second operand)
                    if (exec_q == 8'd92) op2_val <= pc;
                    state <= S_RETIS2;
                end
                S_RETIS2: begin                     // consume popped PSW
                    if (exec_q == 8'd45) begin
                        // ret (NEC V60 manual p.7-86; MAME opRET): the
                        // second word is AP (R29), not the PSW. One write
                        // port, so SP follows in S_RET3.
                        wen <= 1'b1; waddr <= 5'd29;
                        wdata <= mem_rdata;
                        state <= S_RET3;
                    end else if (exec_q == 8'd92 &&
                                 ((mem_rdata[28] && mem_rdata[25:24] != 2'd0)
                                  || mem_rdata[25:24] < psw[25:24])) begin
                        // retiu (p.7-88): "An Illegal Data Field exception
                        // will occur if the execution level field in the
                        // PSW is not 0 and the ISP flag is set or if an
                        // attempt is made to return to a more privileged
                        // execution level." The PSW is the one just
                        // popped: nothing is restored, SP stays, and the
                        // frame holds retiu's own address. (The prefetch
                        // unit was sent to the popped PC a step ago; the
                        // exception's own jump redirects it.) retis's
                        // page lists the exception without a condition
                        // and is left alone: at level 0 it cannot return
                        // to a more privileged level, and nothing says
                        // the IS test applies to it.
                        pc <= op2_val;
                        ins_xcp(3'd4, 16'h1400);
                    end else begin
                        psw_wen <= 1'b1; psw_wdata <= mem_rdata;
                        wen <= 1'b1; waddr <= 5'd31;
                        // count.h.r: a halfword, zero-extended (manual
                        // p.7-87); a register or memory operand brought
                        // its upper half along until 2026-11-11
                        wdata <= rd_a + 32'd8 + {16'd0, op1_val[15:0]};
                        state <= S_FETCH;
                    end
                end
                S_RET3: begin                       // ret: discard num bytes
                    wen <= 1'b1; waddr <= 5'd31;
                    wdata <= rd_a + 32'd8 + op1_val;
                    if (exec_q == 8'd87) begin      // prepare: SP - 4 - num
                        wdata <= rd_a - 32'd4 - op1_val;
                        pc <= next_seq_pc;
                    end
                    state <= S_FETCH;
                end
                S_CALL2: begin                      // call: next PC pushed
                    wen <= 1'b1; waddr <= 5'd31;    // comb; SP -= 8, jump
                    wdata <= rd_a - 32'd8;
                    pc <= op1_ea_q; pc_jump <= 1'b1;
                    state <= S_FETCH;
                end

                S_POP_RD: begin                     // rsr / pop consume
                    if (exec_q == 8'd27) begin
                        pc <= mem_rdata; pc_jump <= 1'b1; state <= S_FETCH;
                    end else if (exec_q == 8'd112) begin    // in: to dst
                        wb_res_q <= mem_rdata; state <= S_WB;
                    end else if (exec_q == 8'd86) begin     // dispose: FP
                        wen <= 1'b1; waddr <= 5'd30;
                        wdata <= mem_rdata;
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else begin
                        // pop: the destination operand now, with the
                        // stepped SP in the register file (op1_next -> S_WB)
                        wb_res_q <= mem_rdata; state <= S_OP1_EA;
                    end
                end

                // -------------------------------------------- writeback
                S_WB: begin
                    if (wb_isreg) begin
                        wen <= 1'b1; waddr <= wb_reg;
                        wdata <= (wb_old & ~wmask(wb_to_op1 ? s1_q : s2_q))
                               | (wb_res_q & wmask(wb_to_op1 ? s1_q : s2_q));
                    end
                    // memory write driven combinationally this state
                    if (exec_q == 8'd41) state <= S_WB2;
                    else begin pc <= next_seq_pc; state <= S_FETCH; end
                end
                S_WB2: begin                        // xch second half
                    if (op1_isreg) begin
                        wen <= 1'b1; waddr <= op1_reg_q;
                        wdata <= (op1_val & ~wmask(s1_q))
                               | (op2_val & wmask(s1_q));
                    end
                    pc <= next_seq_pc; state <= S_FETCH;
                end

                // -------------------------------------------- string ops
                S_XCP_VEC: state <= S_XCP_P1;       // vector read in flight
                S_XCP_P1: begin                     // consume vector word
                    xcp_tgt <= mem_rdata;           // (pushes drive comb)
                    state <= S_XCP_P2;
                end
                S_XCP_P2: begin
                    if (xcp_irq) begin
                        wen <= 1'b1; waddr <= 5'd31;   // SP -= 8
                        wdata <= rd_a - 32'd8;
                        pc <= xcp_tgt; pc_jump <= 1'b1;
                        state <= S_FETCH;
                    end else
                        state <= S_XCP_P3;
                end
                S_XCP_P3: begin
                    if (xcp_parm)                   // chlvl: one more push
                        state <= S_XCP_P4;
                    else begin
                        wen <= 1'b1; waddr <= 5'd31;    // SP -= 12
                        wdata <= rd_a - 32'd12;
                        pc <= xcp_tgt; pc_jump <= 1'b1;
                        state <= S_FETCH;
                    end
                end
                S_XCP_P4: begin                     // parameter pushed
                    wen <= 1'b1; waddr <= 5'd31;    // (comb): SP -= 16
                    wdata <= rd_a - 32'd16;
                    xcp_parm <= 1'b0;
                    pc <= xcp_tgt; pc_jump <= 1'b1;
                    state <= S_FETCH;
                end

                // ------------------------------------- ldtask / sttask
                // A wait before every access, in which tk_idx takes the
                // next slot; the counts are NEC's two task rows (dwell
                // table).
                S_TK_RD: begin
                    if (dw_cnt != 8'd0) begin
                        dw_cnt <= dw_cnt - 8'd1;
                        tk_idx <= lo_bit36(tk_mask);
                    end else if (tk_mask == 36'd0) begin
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else
                        state <= S_TK_CONSUME;      // read in flight
                end
                S_TK_CONSUME: begin
                    if (tk_idx < 6'd5) begin        // TKCW or a stack
                        preg_wen <= 1'b1; preg_wdata <= mem_rdata;
                        pw_ovr_q <= 1'b1; pw_sel_q <= tk_psel(tk_idx);
                    end else begin                  // R0..R30
                        wen <= 1'b1; waddr <= 5'(tk_idx - 6'd5);
                        wdata <= mem_rdata;
                    end
                    tk_mask[tk_idx] <= 1'b0;
                    tk_ptr <= tk_ptr + 32'd4;
                    dw_cnt <= DW_LDT1;
                    state <= S_TK_RD;
                end
                S_TK_WR: begin
                    if (dw_cnt != 8'd0) begin
                        dw_cnt <= dw_cnt - 8'd1;
                        tk_idx <= lo_bit36(tk_mask);
                    end else if (tk_mask == 36'd0) begin
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else begin
                        tk_mask[tk_idx] <= 1'b0;    // written this cycle
                        tk_ptr <= tk_ptr + 32'd4;   // (comb): next slot
                        dw_cnt <= DW_STT1;
                    end
                end

                S_STR_LEN1: begin
                    str_cnt <= ext1_b[7] ? rd_a : {25'd0, ext1_b[6:0]};
                    state <= (str_mode == 2'd2) ? S_STR_SETUP : S_STR_LEN2;
                end
                S_STR_LEN2: begin
                    str_len2 <= ext2_b[7] ? rd_a : {25'd0, ext2_b[6:0]};
                    state <= S_STR_SETUP;
                end
                S_STR_SETUP: begin
                    // latch dest before any read: the down-copy's first
                    // address depends on it
                    str_ch <= rd_a[15:0] & wmask16(s2_q);   // R26 (comb)
                    str_e1 <= (str_cnt == 32'd0);
                    str_e2 <= (str_len2 == 32'd0);
                    if (str_mode == 2'd2) begin
                        str_dest <= str_cnt;
                        if (str_cnt == 32'd0) begin
                            flags_wen <= 1'b1;      // empty scan: Z = 1
                            flags_wdata <= {psw[3:1], 1'b1};
                            state <= S_STR_END1;
                        end else
                            state <= S_STR_RD;
                    end else begin
                        // the shorter length, or cmpcf's longer one
                        str_dest <= str_lim;
                        if (str_lim == 32'd0) begin
                            if (str_mode == 2'd3) begin
                                // cmpc with an empty string has "reached the
                                // end": S = src longer, Z = equal length;
                                // cmpcs has not met its stop character
                                flags_wen <= 1'b1;
                                flags_wdata <= {str_stop | psw[3], psw[2],
                                                str_cnt > str_len2,
                                                str_cnt == str_len2};
                            end else if (str_stop) begin
                                // movcs, nothing to move: no stop
                                // character found, CY = 1
                                flags_wen <= 1'b1;
                                flags_wdata <= {1'b1, psw[2:0]};
                            end
                            // movcfu with nothing to copy can still have
                            // a whole dst to fill (svf's boot RAM clear is
                            // exactly that: slen 0, dlen 0x7FFE)
                            state <= (str_fill && str_cnt < str_len2)
                                     ? S_STR_FILL : S_STR_END1;
                        end else
                            state <= S_STR_RD;
                    end
                end
                S_STR_RD: state <= S_STR_WR;
                S_STR_WR: begin
                    if (str_mode == 2'd2) begin
                        // scan: skip stops at the first element != char
                        // (op2); search (schcu) at the first element ==
                        if ((((mem_rdata & wmask(s2_q))
                              != (op2_val & wmask(s2_q)))) ^ str_search) begin
                            flags_wen <= 1'b1;
                            flags_wdata <= {psw[3:1], 1'b0};   // Z = 0
                            state <= S_STR_END1;
                        end else if (str_i + 32'd1 == str_cnt) begin
                            str_i <= str_i + 32'd1;
                            flags_wen <= 1'b1;
                            flags_wdata <= {psw[3:1], 1'b1};   // Z = 1
                            state <= S_STR_END1;
                        end else begin
                            str_i <= str_i + 32'd1;
                            state <= S_STR_RD;
                        end
                    end else if (str_mode == 2'd3) begin
                        // cmpc: hold the src element, fetch the dst one
                        str_c1 <= (str_cf && str_e1) ? {16'd0, str_ch}
                                                     : mem_rdata & wmask(s2_q);
                        state <= S_STR_RD2;
                    end else begin
                        // copy: write happened combinationally this cycle
                        str_i <= str_i + 32'd1;
                        state <= (str_i + 32'd1 != str_dest) ? S_STR_RD
                               : (str_fill && str_cnt < str_len2)
                                 ? S_STR_FILL : S_STR_END1;
                        // MOVCS (NEC V60 manual p.7-58): "copied to the
                        // destination string until the end of the source
                        // or destination string is reached or the stop
                        // character specified by R26 is detected in the
                        // source string"; CY "Cleared if the stop
                        // character is found, otherwise set"; R28 / R27
                        // "the address of the next logical character to
                        // be transferred". The stop character is moved
                        // and the pointers end behind it. MAME
                        // (opMOVSTRUB/UH, bStop) moves it too, leaves the
                        // pointers ON it and never writes CY.
                        if (str_stop) begin
                            if ((mem_rdata & wmask(s2_q))
                                == {16'd0, str_ch}) begin
                                flags_wen <= 1'b1;
                                flags_wdata <= {1'b0, psw[2:0]};
                                state <= S_STR_END1;
                            end else if (str_i + 32'd1 == str_dest) begin
                                flags_wen <= 1'b1;
                                flags_wdata <= {1'b1, psw[2:0]};
                            end
                        end
                    end
                end
                S_STR_RD2: state <= S_STR_CMP;
                S_STR_CMP: begin
                    // cmpc (NEC V60 manual p.7-24, Compare Character): stop
                    // at the first disagreement (S = src > dst unsigned,
                    // Z = 0, R28/R27 left ON the disagreeing elements) or at
                    // the end of the shorter string (S = src longer, Z =
                    // equal length, R28/R27 just past the compared span).
                    // CY/OV unchanged. MAME opCMPSTRB/H (op7a.hxx) agrees on
                    // the flags but writes R28/R27 = LENGTH + i, not the
                    // addresses the manual specifies; this follows the
                    // manual, as the core's movcu/skpcu already do for the
                    // same registers.
                    //
                    // CMPCF (p.7-25): "the shorter string will be
                    // automatically extended using the fill character in
                    // R26 to the longer string length", so the walk runs
                    // to the longer length and a used-up string gives the
                    // fill character without a bus read; its pointer stays
                    // just past its last element (S_STR_END1/END2). With no
                    // disagreement the page's own sentences stand: S "will
                    // indicate the shorter string", Z "if and only if the
                    // character strings are of identical length and
                    // contents". MAME writes the fill character into
                    // memory behind the shorter string and compares the
                    // shorter length only.
                    //
                    // CMPCS (p.7-26): also stops when "the stop character
                    // in R26 is detected in either string". CY "Cleared
                    // if the stop character is detected in either string,
                    // otherwise it is set", which is read here as holding
                    // for a disagreement too (one element the stop
                    // character, the other not: CY = 0). Two equal stop
                    // characters end it with Z = 1, S = 0 and R28 / R27 on
                    // them. MAME tests the stop character only after an
                    // equal pair and leaves Z = 0 there.
                    if (str_c1 != cmp_c2) begin
                        flags_wen <= 1'b1;
                        flags_wdata <= {str_stop ? !cmp_sd : psw[3], psw[2],
                                        str_c1 > cmp_c2, 1'b0};
                        state <= S_STR_END1;
                    end else if (cmp_sd) begin
                        flags_wen <= 1'b1;
                        flags_wdata <= {1'b0, psw[2], 2'b01};
                        state <= S_STR_END1;
                    end else begin
                        str_i <= str_i + 32'd1;
                        if (str_i + 32'd1 == str_cnt)  str_e1 <= 1'b1;
                        if (str_i + 32'd1 == str_len2) str_e2 <= 1'b1;
                        if (str_i + 32'd1 == str_dest) begin
                            flags_wen <= 1'b1;
                            flags_wdata <= {str_stop | psw[3], psw[2],
                                            str_cnt > str_len2,
                                            str_cnt == str_len2};
                            state <= S_STR_END1;
                        end else
                            state <= S_STR_RD;
                    end
                end
                S_STR_FILL: begin
                    // MOVCF (NEC V60 manual p.7-57, Move Character with
                    // Filler): positions min(slen,dlen)..dlen-1 of dst get
                    // the fill character in R26 (its low byte/halfword);
                    // flags unchanged. Write happened combinationally this
                    // cycle. MAME opMOVSTRUB/UH(bFill=1, bStop=0),
                    // op7a.hxx, agrees: fill only when slen < dlen.
                    // movcfd: the same positions counted from dst's tail
                    // (str_a2), so after the min(slen, dlen) elements moved
                    // from the two tails the fill goes on downward to
                    // dst's head, one falling address after another. MAME's
                    // two sizes disagree with each other here (the byte
                    // form fills the tail behind a head-aligned copy, the
                    // halfword form the head, over what it has just
                    // copied); its final R28 / R27 are these.
                    str_i <= str_i + 32'd1;
                    if (str_i + 32'd1 == str_len2) state <= S_STR_END1;
                end
                S_STR_END1: begin                   // R28 = final src pointer
                    wen <= 1'b1; waddr <= 5'd28;
                    // (str_a1, the element address at the final index)
                    // movcfu: str_i has run on through the fill, but
                    // R28 is the next SOURCE element = src + min*elem
                    // (manual "address of the next logical character";
                    // MAME R28 = m_op1 + i taken before the fill loop).
                    // The downward copy: one element below the last one
                    // moved, src + (slen - n - 1) * elem.
                    // skpcd (NEC V60 manual p.7-102, SKPC): the
                    // element that ended the scan, counted from the
                    // tail; if none did, the one past the string in
                    // the scan direction, src - elem (str_i = cnt).
                    // MAME opSEARCHDB/DH agree on R28.
                    wdata <= str_a1;
                    state <= S_STR_END2;
                end
                S_STR_END2: begin                   // R27 = dst pointer / index
                    wen <= 1'b1; waddr <= 5'd27;
                    unique case (str_mode)
                        2'd0, 2'd1, 2'd3: wdata <= str_a2;  // copies, cmpc*
                        // skpcu/skpcd: "the number of characters
                        // (offset) from the start position to the skip
                        // end position" (manual p.7-102). For skpcd the
                        // start is the tail, so this is NOT the element's
                        // index from the head, which MAME writes
                        // (opSEARCHDH R27 = i); docs/OPEN-QUESTIONS.md Q47.
                        default: wdata <= str_i;
                    endcase
                    pc <= next_seq_pc; state <= S_FETCH;
                end

                // ------------------------------------------ bit strings
                S_BS_LEN: begin                     // blen: Rn or 7-bit imm
                    bs_len <= ext1_b[7] ? rd_a : {25'd0, ext1_b[6:0]};
                    state <= S_BS_ADDR;
                end
                S_BS_ADDR: begin
                    // the downward form starts at the LAST bit of each
                    // string (offset + len - 1, as MAME's opMOVBSD); a bit
                    // address is byte (offset >>> 3), bit (offset & 7)
                    bs_sa <= op1_ea_q + {{3{bs_o1[31]}}, bs_o1[31:3]};
                    bs_sb <= bs_o1[2:0];
                    bs_da <= op2_ea_q + {{3{bs_o2[31]}}, bs_o2[31:3]};
                    bs_db <= bs_o2[2:0];
                    bs_i <= 32'd0;
                    bs_needs <= 1'b1; bs_needd <= 1'b1; bs_wpend <= 1'b0;
                    if (bs_len == 32'd0) begin      // nothing to move: no
                        pc <= next_seq_pc;          // accesses, R27/R28 kept
                        state <= S_FETCH;
                    end else
                        state <= S_BS_NEXT;
                end
                S_BS_NEXT: begin                    // access issued comb
                    if (bs_needs) state <= S_BS_CAPS;
                    else if (bs_wpend) bs_wpend <= 1'b0;
                    else if (bs_needd) state <= S_BS_CAPD;
                    else state <= S_BS_BIT;
                end
                S_BS_CAPS: begin
                    bs_sd <= mem_rdata[7:0]; bs_needs <= 1'b0;
                    state <= S_BS_NEXT;
                end
                S_BS_CAPD: begin
                    bs_dd <= mem_rdata[7:0]; bs_needd <= 1'b0;
                    state <= S_BS_NEXT;
                end
                S_BS_BIT: begin
                    unique case (bs_op)             // bdst <- ...
                        3'd0: bs_dd[bs_db] <=  bs_sd[bs_sb];
                        3'd1: bs_dd[bs_db] <= ~bs_sd[bs_sb];
                        3'd2: bs_dd[bs_db] <=  bs_sd[bs_sb] & bs_dd[bs_db];
                        3'd3: bs_dd[bs_db] <= ~bs_sd[bs_sb] & bs_dd[bs_db];
                        3'd4: bs_dd[bs_db] <=  bs_sd[bs_sb] | bs_dd[bs_db];
                        3'd5: bs_dd[bs_db] <= ~bs_sd[bs_sb] | bs_dd[bs_db];
                        3'd6: bs_dd[bs_db] <=  bs_sd[bs_sb] ^ bs_dd[bs_db];
                        default:
                              bs_dd[bs_db] <= ~bs_sd[bs_sb] ^ bs_dd[bs_db];
                    endcase
                    bs_i <= bs_i + 32'd1;
                    if (bs_i + 32'd1 == bs_len)
                        state <= S_BS_FLUSH;        // R27/R28 stay on the
                    else begin                      // bytes of this last bit
                        if (bs_sb == (bs_down ? 3'd0 : 3'd7)) begin
                            bs_sa <= bs_down ? bs_sa - 32'd1 : bs_sa + 32'd1;
                            bs_needs <= 1'b1;
                        end
                        if (bs_db == (bs_down ? 3'd0 : 3'd7)) begin
                            bs_wa <= bs_da;
                            bs_da <= bs_down ? bs_da - 32'd1 : bs_da + 32'd1;
                            bs_wpend <= 1'b1; bs_needd <= 1'b1;
                        end
                        bs_sb <= bs_down ? bs_sb - 3'd1 : bs_sb + 3'd1;
                        bs_db <= bs_down ? bs_db - 3'd1 : bs_db + 3'd1;
                        state <= (bs_sb == (bs_down ? 3'd0 : 3'd7) ||
                                  bs_db == (bs_down ? 3'd0 : 3'd7))
                                 ? S_BS_NEXT : S_BS_BIT;
                    end
                end
                S_BS_FLUSH: state <= S_BS_END1;     // last dst byte (comb)
                S_BS_END1: begin
                    // NEC manual: afterwards R28/R27 hold the addresses of
                    // the bytes containing the final bit of each string
                    wen <= 1'b1; waddr <= 5'd28; wdata <= bs_sa;
                    state <= S_BS_END2;
                end
                S_BS_END2: begin
                    wen <= 1'b1; waddr <= 5'd27; wdata <= bs_da;
                    pc <= next_seq_pc; state <= S_FETCH;
                end

                // ------------------------------------------ bit fields
                S_BF_LEN: begin : bf_len_st
                    // blen: Rn or a 7-bit immediate; the byte holding the
                    // field (or the search's first bit) is base + offset >>> 3
                    logic [31:0] base, off, n;
                    base = is_bf_ins ? op2_ea_q : op1_ea_q;
                    off  = is_bf_ins ? bs_off2  : bs_off1;
                    n    = bf_ext[7] ? rd_a : {25'd0, bf_ext[6:0]};
                    // the downward search starts at the string's last bit
                    // (offset + length - 1), as the downward bit-string
                    // moves do (S_BS_ADDR)
                    if (sb_down) off = off + n - 32'd1;
                    bs_len <= n;
                    bs_sa <= base + {{3{off[31]}}, off[31:3]};
                    bs_sb <= off[2:0];
                    bs_i  <= 32'd0;
                    if ((is_bf_ext || is_bf_ins) &&
                        ((|n[31:6]) ||
                         ({4'd0, off[2:0]} + {1'b0, n[5:0]}) > 7'd32)) begin
                        // Illegal Data Field (#20, 1400h). EXTBF p.7-41,
                        // INSBF p.7-49, CMPBF p.7-23: "The sum of the bit
                        // offset and the bit field length must not exceed
                        // thirty-two, otherwise an Illegal Data Field
                        // exception will occur"; p.8-7: "Should a length
                        // greater than 32 bits be specified, an illegal
                        // data field exception will occur"; p.2-8: a field
                        // starts "at any bit position in memory", subject
                        // "only to the constraint that the bit field not
                        // span a length of greater than four bytes".
                        // "Bit offset" has two readings: the offset as
                        // written (a displacement or an index register,
                        // any 32-bit value), or its part within the first
                        // byte. A field that runs past the fourth byte
                        // from its first is refused under both, and that
                        // is the test made here; an offset of 8 or more
                        // whose field ends inside those four bytes is
                        // refused only under the first reading and still
                        // computes (OPEN-QUESTIONS Q68). Until 2026-11-23
                        // the core computed all of them, on the bits of
                        // the field that the dword read reached. Nothing
                        // is read, written or stored.
                        ins_xcp(3'd4, 16'h1400);
                    end else if (is_sb && n == 32'd0) begin
                        // empty search: Z = 1, dst = 0, R28 untouched (MAME's
                        // loop never runs)
                        flags_wen <= 1'b1;
                        flags_wdata <= {psw[3:1], 1'b1};
                        wb_res_q <= 32'd0;
                        state <= S_WB;
                    end else
                        state <= is_sb ? S_SB_RD : S_BF_RD;
                end
                S_BF_RD: state <= S_BF_CAP;          // dword read (comb)
                S_BF_CAP: begin
                    if (is_bf_ins) begin
                        wb_res_q <= bf_ins;
                        state <= S_BF_WR;
                    end else if (is_bf_cmp) begin
                        op1_val <= bf_res;           // S_EXEC compares
                        bf_done <= 1'b1;
                        state <= S_EXEC;
                    end else begin
                        wb_res_q <= bf_res;          // extbf: to dst via WB
                        state <= S_WB;
                    end
                end
                S_BF_WR: begin                       // write issued comb
                    pc <= next_seq_pc; state <= S_FETCH;
                end

                // sch0bsu / sch1bsu (NEC V60 manual SCH0BS p.7-94 / SCH1BS p.7-95; MAME
                // opSCHBS, op7a.hxx): scan upward for the first 0 (or 1) bit;
                // dst = its offset from the string start (Z = 0), or blen
                // when none (Z = 1); R28 = the byte holding the detected or
                // final bit; CY/OV/S unchanged. The offset is relative to the
                // start, as MAME writes it and as radmu's decoder needs (it
                // adds dst + 1 to its own bit cursor, 07FD2E).
                // sch0bsd / sch1bsd (2026-11-23; no game runs one and MAME
                // has neither): the same scan from the string's last bit
                // toward its first. dst is again the number of bits passed
                // from the starting bit, which here is the tail, as skpcd /
                // schcd count their elements (Q47); none found: blen, "the
                // bit offset of the next logical bit string after the
                // searched bit string" taken in the direction of the scan.
                // The page does not say from which end a downward offset is
                // counted (OPEN-QUESTIONS Q68).
                S_SB_RD: state <= S_SB_CAP;          // byte read (comb)
                S_SB_CAP: begin
                    bs_sd <= mem_rdata[7:0];
                    state <= S_SB_BIT;
                end
                S_SB_BIT: begin
                    if (bs_sd[bs_sb] == sb_one) begin
                        wen <= 1'b1; waddr <= 5'd28; wdata <= bs_sa;
                        flags_wen <= 1'b1;
                        flags_wdata <= {psw[3:1], 1'b0};
                        wb_res_q <= bs_i;
                        state <= S_WB;
                    end else if (bs_i + 32'd1 == bs_len) begin
                        wen <= 1'b1; waddr <= 5'd28; wdata <= bs_sa;
                        flags_wen <= 1'b1;
                        flags_wdata <= {psw[3:1], 1'b1};
                        wb_res_q <= bs_len;
                        state <= S_WB;
                    end else begin
                        bs_i <= bs_i + 32'd1;
                        bs_sb <= sb_down ? bs_sb - 3'd1 : bs_sb + 3'd1;
                        if (bs_sb == (sb_down ? 3'd0 : 3'd7)) begin
                            bs_sa <= sb_down ? bs_sa - 32'd1 : bs_sa + 32'd1;
                            state <= S_SB_RD;
                        end
                    end
                end

                // ------------------------------------------ pushm/popm
                // Every access is preceded by a wait (dw_cnt, the dwell
                // table at the state declaration), during which mask_idx
                // takes the next listed register: R31 downward for pushm,
                // R0 upward for popm. The access is issued (comb) in the
                // step that finds dw_cnt at zero.
                S_PUSHM: begin
                    if (dw_cnt != 8'd0) begin
                        dw_cnt <= dw_cnt - 8'd1;
                        mask_idx <= hi_bit32(mask_q);
                    end else if (mask_q == 32'd0) begin
                        wen <= 1'b1; waddr <= 5'd31; wdata <= sp_shadow;
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else begin
                        // wrote this cycle (comb): next register
                        mask_q[mask_idx] <= 1'b0;
                        sp_shadow <= sp_shadow - 32'd4;
                        dw_cnt <= DW_PUSHM1;
                    end
                end
                S_POPM: begin
                    if (dw_cnt != 8'd0) begin
                        dw_cnt <= dw_cnt - 8'd1;
                        mask_idx <= lo_bit32(mask_q);
                    end else if (mask_q == 32'd0) begin
                        wen <= 1'b1; waddr <= 5'd31; wdata <= sp_shadow;
                        pc <= next_seq_pc; state <= S_FETCH;
                    end else
                        state <= S_POPM_CONSUME;    // read in flight
                end
                S_POPM_CONSUME: begin
                    if (mask_idx == 5'd31) begin
                        psw_wen <= 1'b1;
                        psw_wdata <= {psw[31:16], mem_rdata[15:0]};
                    end else begin
                        wen <= 1'b1; waddr <= mask_idx;
                        wdata <= mem_rdata;
                    end
                    mask_q[mask_idx] <= 1'b0;
                    sp_shadow <= sp_shadow + 32'd4;
                    dw_cnt <= DW_POPM1;
                    state <= S_POPM;
                end

                S_DWELL: begin
                    if (dw_cnt == 8'd0)
                        state <= dw_ret;
                    else
                        dw_cnt <= dw_cnt - 8'd1;
                end

                S_TRAP: ;                           // unimplemented: stop

                // halt: PC already points past the halt. Leave only for an
                // interrupt S_FETCH will ACCEPT (an NMI not in service, or
                // IRQ with PSW.IE), so it is taken at once with that PC as
                // the return address. A maskable request with IE clear does
                // not wake the CPU here (the manual does not say it does).
                S_HALT:
                    if ((nmi_pend && !nmi_busy) || (irq && psw[18]))
                        state <= S_FETCH;

                default: state <= S_FETCH;
            endcase
        end
    end

endmodule
