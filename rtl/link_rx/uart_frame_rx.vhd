--------------------------------------------------------------------------------
-- uart_frame_rx : single-wire UART frame receiver with CRC-16 (self-contained).
--
-- This is the whole RX module in one entity: the Cheby Wishbone register slave
-- (`link_rx_regs`, sys_clk), the clock-domain crossing to the RX domain
-- (clk_rx, colibri CDC primitives) and the byte/frame recovery.  It exposes the
-- register interface, a sys-clock `rx_valid_o` activity pulse (used by the
-- top-level LED), and the received payload data plane (`data_lo_o`/`data_hi_o`
-- in sys_clk, last received frame) so `link_stats` can observe it; it consumes
-- the serial line on `rx_i`.
--
-- Register interface (sys_clk) : STATUS (rx_lock / frame_ok / crc_err /
-- frame_err), BAUD, FRAME_RX_CNT, CRC_ERR_CNT, FRAME_ERR_CNT,
-- RX_SEQ, LOST_CNT (the payload is not readable here - it is observed via the
-- data_lo_o/data_hi_o data plane by link_stats).  The baud divider is crossed
-- sys -> clk_rx
-- internally; the recovered payload/status, the managed sequence (last CRC-valid
-- SEQ) and the cumulative lost frames are crossed back into sys_clk
-- (cc_fifo + 2-stage level synchros).
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

library colibri;

entity uart_frame_rx is
    generic (
        DATA_WIDTH  : integer := 48;
        CRC_WIDTH   : integer := 16;

        CRC_POLY    : std_logic_vector(15 downto 0) := x"1021";
        CRC_INIT    : std_logic_vector(15 downto 0) := x"FFFF";
        SEQ_WIDTH   : integer := 16;

        BAUD_WIDTH  : integer := 17;
        SFD         : std_logic_vector(7 downto 0) := x"7E"
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- RX datapath clock domain (clk_rx, ~176.19 MHz)
        clk_rx_i     : in  std_logic;
        rst_rx_n_i   : in  std_logic;

        -- single UART wire in (clk_rx) -> from the internal loopback / external line
        rx_i : in std_logic;

        -- sys-clock activity pulse (a frame was received) -> LED / host observation
        rx_valid_o : out std_logic;

        -- sys-clock data plane : last received frame payload (low/high, fed to
        -- link_stats; no longer surfaced as system registers)
        data_lo_o  : out std_logic_vector(31 downto 0);   -- received[31:0]
        data_hi_o  : out std_logic_vector(DATA_WIDTH-33 downto 0)  -- received[47:32]
    );
end entity uart_frame_rx;

architecture rtl of uart_frame_rx is
    constant N_SB  : integer := (SEQ_WIDTH + 7) / 8;    -- sequence bytes (2)
    constant N_DB  : integer := (DATA_WIDTH + 7) / 8;   -- payload bytes (6)
    constant N_CB  : integer := (CRC_WIDTH + 7) / 8;    -- CRC bytes (2)
    constant CRCF  : integer := DATA_WIDTH + SEQ_WIDTH; -- CRC fold width (64)
    constant N_B   : integer := N_DB + N_SB + N_CB;     -- data bytes after SFD (10)

    -- ---- register-map (sys_clk) output --------------------------------
    signal baud_reg : std_logic_vector(31 downto 0);
    signal stat_rst_sys : std_logic;                  -- 1-cycle pulse: clear RX stats

    -- wrapper counter / status (sys_clk)
    signal last_frame_ok   : std_logic := '0';
    signal last_crc_err    : std_logic := '0';
    signal last_frame_err  : std_logic := '0';
    signal frm_rx_cnt : unsigned(31 downto 0) := (others => '0');
    signal crc_n_cnt  : unsigned(31 downto 0) := (others => '0');
    signal ferr_n_cnt : unsigned(31 downto 0) := (others => '0');

    -- ---- CDC : clk_rx -> sys_clk --------------------------------------
    -- recovered frame FIFO {data, frame_ok, crc_err, frame_err} (51-bit)
    signal rx_fifo_rdata : std_logic_vector(DATA_WIDTH+2 downto 0);
    signal rx_fifo_empty : std_logic;
    signal rx_rden       : std_logic;
    signal rx_rden_d     : std_logic;

    signal rx_data_sys      : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal rx_valid_sys     : std_logic;                 -- 1-cycle pulse: entry valid
    signal rx_frame_ok_sys  : std_logic;
    signal rx_crc_err_sys   : std_logic;
    signal rx_frame_err_sys : std_logic;
    signal rx_lock_sys      : std_logic;
    signal rx_seq_last_sys  : std_logic_vector(SEQ_WIDTH-1 downto 0);
    signal rx_lost_sys      : std_logic_vector(31 downto 0);

    -- 1-bit bus wrappers for the rx_lock level synchronizer
    signal lock_src_vec  : std_logic_vector(0 downto 0);
    signal lock_sync_vec : std_logic_vector(0 downto 0);

    -- ---- CDC : sys_clk -> clk_rx --------------------------------------
    signal baud_b : std_logic_vector(BAUD_WIDTH-1 downto 0);
    signal stat_rst_rx : std_logic;                    -- clk_rx pulse: clear RX stats

    -- ---- CDC cross-domain data (clk_rx, produced by the datapath) ------
    signal rx_data      : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal rx_valid     : std_logic;                      -- 1-cycle pulse: frame done
    signal rx_frame_ok  : std_logic;
    signal rx_crc_err   : std_logic;
    signal rx_frame_err : std_logic;
    signal rx_lock      : std_logic;                      -- SFD seen at least once
    signal rx_seq_last  : std_logic_vector(SEQ_WIDTH-1 downto 0);
    signal rx_lost      : std_logic_vector(31 downto 0);

    -- ---- frame receiver datapath (clk_rx) ------------------------------
    signal baud8_tick  : std_logic;
    signal uart_ready  : std_logic;
    signal uart_err    : std_logic;
    signal uart_data   : std_logic_vector(7 downto 0);

    signal data_reg    : std_logic_vector(DATA_WIDTH-1 downto 0) := (others => '0');
    signal seq_reg     : std_logic_vector(SEQ_WIDTH-1 downto 0)  := (others => '0');
    signal crc_src     : std_logic_vector(CRCF-1 downto 0);      -- {data, seq} fold source
    signal crc_rx      : std_logic_vector(CRC_WIDTH-1 downto 0)  := (others => '0');
    signal crc_calc    : std_logic_vector(CRC_WIDTH-1 downto 0);
    signal crc_ld      : std_logic;   -- crc_load pulse
    signal crc_shift   : std_logic;
    signal crc_in      : std_logic;

    type t_st is (IDLE, COLLECT, CRC_CHECK, CRC_DONE, CRC_FINAL);
    signal fstate  : t_st := IDLE;
    signal bidx    : integer range 0 to N_B+1 := 0;
    signal cidx    : integer range 0 to CRCF+1 := 0;

    signal valid   : std_logic := '0';
    signal okf     : std_logic := '0';
    signal cerr    : std_logic := '0';
    signal ferr    : std_logic := '0';
    signal busy    : std_logic := '0';
    signal got_frame : std_logic := '0';

    -- Automatic sequence management: last CRC-valid SEQ and cumulative lost
    -- frames (forward sequence gap).  Only CRC-valid frames advance seq_last.
    signal seq_last  : std_logic_vector(SEQ_WIDTH-1 downto 0) := (others => '0');
    signal seq_first : std_logic := '0';                -- first CRC-valid frame seen
    signal lost_cnt  : unsigned(31 downto 0) := (others => '0');
begin

    ---------------------------------------------------------------------------
    -- Wrapper counter / status logic (sys_clk).
    ---------------------------------------------------------------------------
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' or stat_rst_sys = '1' then
                last_frame_ok     <= '0';
                last_crc_err      <= '0';
                last_frame_err    <= '0';
                frm_rx_cnt        <= (others => '0');
                crc_n_cnt         <= (others => '0');
                ferr_n_cnt        <= (others => '0');
            else
                -- Frame received from the RX FIFO (clk_rx -> sys) : the latch bits
                -- and counters that feed the RX status/stats registers.
                if rx_valid_sys = '1' then
                    last_frame_ok  <= rx_frame_ok_sys;
                    last_crc_err   <= rx_crc_err_sys;
                    last_frame_err <= rx_frame_err_sys;
                    frm_rx_cnt     <= frm_rx_cnt + 1;
                    if rx_crc_err_sys = '1' then
                        crc_n_cnt <= crc_n_cnt + 1;
                    end if;
                    if rx_frame_err_sys = '1' then
                        ferr_n_cnt <= ferr_n_cnt + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.link_rx_regs
        port map (
            rst_n_i               => rst_sys_n_i,
            clk_i                 => clk_sys_i,
            wb_i                  => wb_i,
            wb_o                  => wb_o,

            STATUS_rx_lock_i      => rx_lock_sys,
            STATUS_frame_ok_i     => last_frame_ok,
            STATUS_crc_err_i      => last_crc_err,
            STATUS_frame_err_i    => last_frame_err,

            BAUD_o                => baud_reg,
            FRAME_RX_CNT_i        => std_logic_vector(frm_rx_cnt),
            CRC_ERR_CNT_i         => std_logic_vector(crc_n_cnt),
            FRAME_ERR_CNT_i       => std_logic_vector(ferr_n_cnt),
            RX_SEQ_i              => x"0000" & rx_seq_last_sys,
            LOST_CNT_i            => std_logic_vector(rx_lost_sys),
            STAT_RST_rst_o        => stat_rst_sys
        );

    ---------------------------------------------------------------------------
    -- RX baud divider (sys_clk -> clk_rx) : level, 2-stage.
    ---------------------------------------------------------------------------
    i_baud_b : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => BAUD_WIDTH,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_rx_i,
            reset_i => not rst_rx_n_i,
            data_i  => baud_reg(BAUD_WIDTH-1 downto 0),
            data_o  => baud_b
        );

    -- RX statistics reset (sys_clk -> clk_rx, pulse).
    i_stat_rst : entity colibri.synchro_pulse
        generic map (
            g_NUM_STAGES => 2
        )
        port map (
            src_clk_i => clk_sys_i,
            dst_clk_i => clk_rx_i,
            pulse_i   => stat_rst_sys,
            pulse_o   => stat_rst_rx
        );

    ---------------------------------------------------------------------------
    -- RX CDC FIFO (clk_rx -> sys_clk) : recovered frame fields.
    ---------------------------------------------------------------------------
    i_rx_fifo : entity colibri.cc_fifo
        generic map (
            g_NUM_WORDS    => 64,
            g_INPUT_WIDTH  => DATA_WIDTH+3,
            g_OUTPUT_WIDTH => DATA_WIDTH+3,
            g_ENABLE_FWFT  => false,
            g_PEEK_NEXT    => false
        )
        port map (
            reset_i     => (not rst_rx_n_i) or (not rst_sys_n_i),
            wrclk_i     => clk_rx_i,
            rdclk_i     => clk_sys_i,
            data_i      => rx_data & rx_frame_ok & rx_crc_err & rx_frame_err,
            wrreq_i     => rx_valid,
            rdreq_i     => rx_rden,
            q_o         => rx_fifo_rdata,
            wrusedw_o   => open,
            rdusedw_o   => open,
            wrempty_o   => open,
            wrfull_o    => open,
            rdempty_o   => rx_fifo_empty,
            rdfull_o    => open,
            wrq_o       => open,
            wrq_valid_o => open
        );

    rx_rden <= not rx_fifo_empty;

    -- Present the popped entry (valid one cycle after rdreq, matching the FIFO's
    -- registered read) to the register file.  Frames arrive far apart, so the
    -- FIFO holds at most one entry at a time.
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                rx_rden_d <= '0';
            else
                rx_rden_d <= rx_rden;
            end if;
        end if;
    end process;

    rx_data_sys      <= rx_fifo_rdata(DATA_WIDTH+2 downto 3);
    rx_frame_ok_sys  <= rx_fifo_rdata(2);
    rx_crc_err_sys   <= rx_fifo_rdata(1);
    rx_frame_err_sys <= rx_fifo_rdata(0);
    rx_valid_sys     <= rx_rden_d;
    rx_valid_o       <= rx_valid_sys;

    -- Data plane : last received frame payload, in sys_clk, aligned with rx_valid_o.
    data_lo_o        <= rx_data_sys(31 downto 0);
    data_hi_o        <= rx_data_sys(DATA_WIDTH-1 downto 32);

    ---------------------------------------------------------------------------
    -- rx_lock (clk_rx) -> sys_clk : level, 2-stage.
    ---------------------------------------------------------------------------
    lock_src_vec(0) <= rx_lock;
    i_rx_lock : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 1,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_sys_i,
            reset_i => not rst_sys_n_i,
            data_i  => lock_src_vec,
            data_o  => lock_sync_vec
        );
    rx_lock_sys <= lock_sync_vec(0);

    ---------------------------------------------------------------------------
    -- Managed sequence / lost count (clk_rx -> sys_clk) : level, 2-stage.
    -- These change only on CRC-valid frames, so a 2-stage level synchronizer is
    -- sufficient (same pattern as the quasi-static baud / freq values).
    ---------------------------------------------------------------------------
    i_rx_seq_last : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => SEQ_WIDTH,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_sys_i,
            reset_i => not rst_sys_n_i,
            data_i  => rx_seq_last,
            data_o  => rx_seq_last_sys
        );

    i_rx_lost : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 32,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_sys_i,
            reset_i => not rst_sys_n_i,
            data_i  => rx_lost,
            data_o  => rx_lost_sys
        );

    ---------------------------------------------------------------------------
    -- UART baud generator (8x tick for the receiver)
    ---------------------------------------------------------------------------
    i_baud : entity work.uart_baud_gen
        generic map (g_baud_acc_width => BAUD_WIDTH - 1)
        port map (
            clk_sys_i       => clk_rx_i,
            rst_n_i         => rst_rx_n_i,
            baudrate_i      => baud_b,
            baud_tick_o     => open,
            baud8_tick_o    => baud8_tick
        );

    ---------------------------------------------------------------------------
    -- general-cores UART receiver (byte-at-a-time, 8x oversampling)
    ---------------------------------------------------------------------------
    i_uart : entity work.uart_async_rx
        port map (
            clk_sys_i   => clk_rx_i,
            rst_n_i     => rst_rx_n_i,
            baud8_tick_i=> baud8_tick,
            rxd_i       => rx_i,
            rx_ready_o  => uart_ready,
            rx_error_o  => uart_err,
            rx_data_o   => uart_data
        );

    ---------------------------------------------------------------------------
    -- CRC accumulator (bit-serial, MSB-first over the recovered payload)
    ---------------------------------------------------------------------------
    i_crc : entity work.crc16_ccitt
        generic map (
            CRC_WIDTH => CRC_WIDTH,
            CRC_POLY  => CRC_POLY,
            CRC_INIT  => CRC_INIT
        )
        port map (
            clk_i      => clk_rx_i,
            rst_n_i    => rst_rx_n_i,
            crc_load   => crc_ld,
            crc_shift  => crc_shift,
            data_in    => crc_in,
            crc_out    => crc_calc
        );

    -- CRC fold source : recovered payload then sequence (48 + 16 = 64 bits).
    crc_src <= data_reg & seq_reg;

    ---------------------------------------------------------------------------
    -- Frame assembler FSM
    ---------------------------------------------------------------------------
    process (clk_rx_i)
    begin
        if rising_edge(clk_rx_i) then
            if rst_rx_n_i = '0' then
                fstate   <= IDLE;
                bidx     <= 0;
                cidx     <= 0;
                data_reg <= (others => '0');
                seq_reg  <= (others => '0');
                crc_rx   <= (others => '0');
                crc_ld   <= '0';
                crc_shift<= '0';
                crc_in   <= '0';
                valid    <= '0';
                okf      <= '0';
                cerr     <= '0';
                ferr     <= '0';
                busy     <= '0';
                got_frame<= '0';
            else
                crc_ld   <= '0';
                crc_shift<= '0';
                crc_in   <= '0';
                valid    <= '0';

                case fstate is
                    when IDLE =>
                        busy <= '0';
                        if uart_ready = '1' then
                            if uart_data = SFD then
                                got_frame <= '1';
                                bidx      <= 1;
                                data_reg  <= (others => '0');
                                seq_reg   <= (others => '0');
                                crc_rx    <= (others => '0');
                                ferr      <= '0';
                                busy      <= '1';
                                fstate    <= COLLECT;
                            end if;
                        end if;

                    when COLLECT =>
                        busy <= '1';
                        -- Latch a framing error on any bad stop bit the receiver
                        -- flags.  uart_ready and uart_err are mutually exclusive
                        -- (a bad stop bit yields uart_err=1/uart_ready=0), so this
                        -- must sit outside the uart_ready guard.  The recovered byte
                        -- (uart_data) is still valid, so it is accumulated below to
                        -- keep the frame assembled and the CRC validable: frame_err
                        -- therefore does not affect data integrity.
                        if uart_err = '1' then
                            ferr <= '1';
                        end if;
                        if uart_ready = '1' or uart_err = '1' then
                            if bidx <= N_DB then                    -- payload bytes
                                data_reg <= data_reg(DATA_WIDTH-9 downto 0) & uart_data;
                                bidx     <= bidx + 1;
                            elsif bidx <= N_DB + N_SB then          -- sequence bytes
                                seq_reg  <= seq_reg(SEQ_WIDTH-9 downto 0) & uart_data;
                                bidx     <= bidx + 1;
                            else                                    -- CRC bytes
                                crc_rx <= crc_rx(CRC_WIDTH-9 downto 0) & uart_data;
                                if bidx = N_B then                  -- last byte of the frame
                                    fstate <= CRC_CHECK;
                                    cidx   <= 0;
                                else
                                    bidx <= bidx + 1;
                                end if;
                            end if;
                        end if;

                    when CRC_CHECK =>
                        -- re-fold the recovered {payload, seq} (MSB-first) into the
                        -- CRC, then compare to the received CRC
                        if cidx <= CRCF then
                            if cidx = 0 then
                                crc_ld <= '1';           -- load CRC_INIT
                            else
                                crc_shift <= '1';
                                crc_in     <= crc_src(CRCF - cidx);
                            end if;
                            cidx <= cidx + 1;
                            if cidx = CRCF then
                                fstate <= CRC_DONE;        -- let the final fold register
                            end if;
                        end if;

                    when CRC_DONE =>
                        -- crc16_ccitt folds on a registered crc_shift, so the last
                        -- (bit0) fold only lands in crc_calc one cycle after the
                        -- CRC_CHECK shift pulse.  Dwell a cycle before comparing.
                        fstate <= CRC_FINAL;

                    when CRC_FINAL =>
                        if crc_calc = crc_rx then
                            okf  <= '1';
                            cerr <= '0';
                        else
                            okf  <= '0';
                            cerr <= '1';
                        end if;
                        valid <= '1';
                        busy  <= '0';
                        fstate<= IDLE;

                    when others =>
                        fstate <= IDLE;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Automatic sequence management.
    --
    -- Track the last CRC-valid SEQ and accumulate the frames lost, detected as a
    -- forward sequence gap between two consecutive CRC-valid frames.  Only
    -- CRC-valid frames advance the reference sequence, so the forward gap equals
    -- the frames lost; a wrap of 0 or a backward/duplicate gap (>= 32768) is
    -- ignored.  The register layer only reads the results (RX_SEQ / LOST_CNT).
    ---------------------------------------------------------------------------
    process (clk_rx_i)
        variable gap : unsigned(SEQ_WIDTH-1 downto 0);   -- forward sequence gap (16-bit wrap)
    begin
        if rising_edge(clk_rx_i) then
            if rst_rx_n_i = '0' or stat_rst_rx = '1' then
                seq_last  <= (others => '0');
                seq_first <= '0';
                lost_cnt  <= (others => '0');
            else
                if valid = '1' and okf = '1' then
                    if seq_first = '0' then
                        seq_last  <= seq_reg;
                        seq_first <= '1';
                    else
                        gap := unsigned(seq_reg) - (unsigned(seq_last) + 1);
                        if gap /= 0 and gap < 32768 then
                            lost_cnt <= lost_cnt + resize(gap, 32);
                        end if;
                        seq_last <= seq_reg;
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- Expose the recovered frame fields to the CDC crossing.
    rx_data      <= data_reg;
    rx_seq_last  <= seq_last;
    rx_lost      <= std_logic_vector(lost_cnt);
    rx_valid     <= valid;
    rx_frame_ok  <= okf;
    rx_crc_err   <= cerr;
    rx_frame_err <= ferr;
    rx_lock      <= got_frame;

end architecture rtl;
