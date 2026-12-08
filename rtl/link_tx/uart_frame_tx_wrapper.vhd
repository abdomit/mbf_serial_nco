--------------------------------------------------------------------------------
-- uart_frame_tx_wrapper : UART frame transmitter (register wrapper + datapath child).
--
-- This is the project's TX **register module** (kept for the Wishbone register
-- slave `link_tx_regs` at sys_clk and the inline loopback error injector), but its
-- frame serializer is now the **folder-sourced** always-on child block
-- `tune_pll_serial_tx/uart_frame_tx` (instantiated in the clk_tx domain).  The child
-- is a simplified, self-contained, single-clock, always-on transmitter: it streams
-- `data_i` continuously on the wire and re-latches the LIVE payload at the start of
-- every auto-looped frame, so the serial link always carries the freshest
-- `signal_gen` sample.
--
-- Ports are unchanged from the previous full register module, so the top-level
-- wiring is identical except the entity name.
--
-- Register interface (sys_clk) : STATUS (tx_busy = a "streaming started" latch) /
-- ERR_CTRL / ERR_RATE / ERR_STAT.  The child always auto-loops and uses a fixed
-- on-chip baud divider (0x10000), so the old CTRL (auto_loop), BAUD and FRAME_TX_CNT
-- registers have been removed from link_tx_regs.  The ERR_* registers still drive the
-- inline error injector on the serial line.  The injector's own baud counter is fed a
-- hardcoded 0x10000 (the child's fixed divider) so its byte/bit counter stays aligned
-- with the wire rate.
--
-- The datapath (CRC, byte mux, UART, baud, FSM) is entirely inside the child
-- `tune_pll_serial_tx/uart_frame_tx`; this wrapper only owns the register slave, the
-- sys<->clk_tx CDC for the error-injection control/status, and the error injector.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

library colibri;

entity uart_frame_tx_wrapper is
    generic (
        DATA_WIDTH  : integer := 48;
        CRC_WIDTH   : integer := 16;

        CRC_POLY    : std_logic_vector(15 downto 0) := x"1021";
        CRC_INIT    : std_logic_vector(15 downto 0) := x"FFFF";

        BAUD_WIDTH  : integer := 17;                 -- baudrate divider width
        SFD         : std_logic_vector(7 downto 0) := x"7E";
        GAP_CLOCKS  : integer := 96                  -- idle clk cycles between loop frames
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- TX datapath clock domain (clk_tx, ~176.19 MHz)
        clk_tx_i     : in  std_logic;
        rst_tx_n_i   : in  std_logic;

        -- clk_tx-domain data plane (from the top-level TX data CDC): the payload
        -- to send, delivered with a one-clock valid pulse.  The always-on child
        -- needs a single pulse to start, then streams continuously.
        data_i        : in std_logic_vector(DATA_WIDTH-1 downto 0);
        data_valid_i  : in std_logic;                      -- 1-cycle pulse: send data_i
        tx_ready_o    : out std_logic;                     -- always ready (child is always-on)

        -- single UART wire out (clk_tx) -> internal loopback / external line.  The
        -- loopback error injector sits inline: the line is clean when injection is
        -- disabled (ERR_CTRL.en=0) and corrupted when enabled.
        tx_o          : out std_logic
    );
end entity uart_frame_tx_wrapper;

architecture rtl of uart_frame_tx_wrapper is
    -- number of payload / sequence bytes in the frame (the CRC is computed by the child)
    constant SEQ_WIDTH : integer := 16;                     -- per-frame sequence width
    constant N_DB      : integer := (DATA_WIDTH + 7) / 8;   -- payload bytes (6)
    constant N_SB      : integer := (SEQ_WIDTH + 7) / 8;    -- sequence bytes (2)

    -- ---- register-map (sys_clk) outputs --------------------------------
    signal err_en     : std_logic;
    signal err_class  : std_logic;
    signal err_style  : std_logic;
    signal err_trig   : std_logic;
    signal err_rate   : std_logic_vector(31 downto 0);

    -- re-assembled write-register outputs (sys_clk)
    signal err_ctrl   : std_logic_vector(2 downto 0);       -- {style,class,en}

    -- wrapper counter / status (sys_clk)
    signal inj_cnt     : unsigned(31 downto 0) := (others => '0');
    signal inj_done    : std_logic := '0';

    -- ---- CDC (sys_clk <-> clk_tx) --------------------------------------
    -- The child's baud divider is fixed at 0x10000 (see the always-on child).  The
    -- error injector's own baud counter must track the same rate, so it is fed this
    -- constant, not a register.  Keep it equal to the child's BAUD_CONST (0x10000) —
    -- if the child's divider changes, this must change with it or the injector's
    -- bit-tick will desync from the wire.
    constant baud_a     : std_logic_vector(BAUD_WIDTH-1 downto 0)
        := std_logic_vector(to_unsigned(16#10000#, BAUD_WIDTH));
    signal err_ctrl_a  : std_logic_vector(2 downto 0);
    signal err_rate_a  : std_logic_vector(31 downto 0);
    signal err_trig_a  : std_logic;
    signal err_done_tx : std_logic;                          -- clk_tx injector done

    -- crossed back into sys_clk
    signal busy_latch  : std_logic := '0';                   -- clk_tx: streaming started
    signal busy_src_vec : std_logic_vector(0 downto 0);
    signal busy_sync_vec: std_logic_vector(0 downto 0);
    signal tx_busy_sys : std_logic;
    signal err_done_sys: std_logic;                          -- 1-cycle pulse

    -- ---- frame serializer (clk_tx datapath child) ----------------------
    signal line_clean : std_logic;                           -- raw serial line (pre-injector)
begin

    ---------------------------------------------------------------------------
    -- Re-assemble the register write outputs.
    ---------------------------------------------------------------------------
    err_ctrl <= err_style & err_class & err_en;

    ---------------------------------------------------------------------------
    -- Wrapper counter / status logic (sys_clk).
    ---------------------------------------------------------------------------
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                inj_cnt      <= (others => '0');
                inj_done     <= '0';
            else
                -- Error injection done (clk_tx -> sys): count and latch the flag.
                if err_done_sys = '1' then
                    inj_cnt  <= inj_cnt + 1;
                    inj_done <= '1';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.link_tx_regs
        port map (
            rst_n_i                => rst_sys_n_i,
            clk_i                  => clk_sys_i,
            wb_i                   => wb_i,
            wb_o                   => wb_o,

            STATUS_tx_busy_i       => tx_busy_sys,

            ERR_CTRL_en_o          => err_en,
            ERR_CTRL_class_o       => err_class,
            ERR_CTRL_style_o       => err_style,
            ERR_CTRL_trigger_o     => err_trig,
            ERR_RATE_o             => err_rate,
            ERR_STAT_i             => inj_done & "0000000" & std_logic_vector(inj_cnt(23 downto 0))
        );

    ---------------------------------------------------------------------------
    -- Error-injection control / rate (sys_clk -> clk_tx) : level, 2-stage.
    ---------------------------------------------------------------------------
    i_err_ctrl : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 3,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_tx_i,
            reset_i => not rst_tx_n_i,
            data_i  => err_ctrl,
            data_o  => err_ctrl_a
        );

    i_err_rate : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 32,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_tx_i,
            reset_i => not rst_tx_n_i,
            data_i  => err_rate,
            data_o  => err_rate_a
        );

    -- Single-shot trigger (sys_clk -> clk_tx, pulse).
    i_err_trig : entity colibri.synchro_pulse
        generic map (
            g_NUM_STAGES => 2
        )
        port map (
            src_clk_i => clk_sys_i,
            dst_clk_i => clk_tx_i,
            pulse_i   => err_trig,
            pulse_o   => err_trig_a
        );

    ---------------------------------------------------------------------------
    -- Cross status back into sys_clk.
    ---------------------------------------------------------------------------
    -- Streaming-active (clk_tx) -> sys_clk : level, 2-stage.  The child is always-on
    -- once started, so busy tracks a latched "first data_valid_i seen" flag.
    busy_src_vec(0) <= busy_latch;
    i_tx_busy : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 1,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => clk_sys_i,
            reset_i => not rst_sys_n_i,
            data_i  => busy_src_vec,
            data_o  => busy_sync_vec
        );
    tx_busy_sys <= busy_sync_vec(0);

    -- err_done (clk_tx) -> sys_clk, pulse.
    i_err_done : entity colibri.synchro_pulse
        generic map (
            g_NUM_STAGES => 2
        )
        port map (
            src_clk_i => clk_tx_i,
            dst_clk_i => clk_sys_i,
            pulse_i   => err_done_tx,
            pulse_o   => err_done_sys
        );

    -- The child is always-on: it never back-pressures, so the transmitter reports
    -- ready and the payload source can stream continuously.
    tx_ready_o <= '1';

    ---------------------------------------------------------------------------
    -- Streaming-active latch (clk_tx): the child starts on the first data_valid_i
    -- pulse, so this goes high once the link begins sending and stays high.  It is
    -- used for STATUS.tx_busy and as the error-injector "busy" reference.
    ---------------------------------------------------------------------------
    process (clk_tx_i)
    begin
        if rising_edge(clk_tx_i) then
            if rst_tx_n_i = '0' then
                busy_latch <= '0';
            elsif data_valid_i = '1' then
                busy_latch <= '1';
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Frame serializer (always-on datapath child, clk_tx domain).
    ---------------------------------------------------------------------------
    i_child : entity work.uart_frame_tx
        generic map (
            DATA_WIDTH  => DATA_WIDTH,
            CRC_WIDTH   => CRC_WIDTH,
            CRC_POLY    => CRC_POLY,
            CRC_INIT    => CRC_INIT,
            BAUD_WIDTH  => BAUD_WIDTH,
            SFD         => SFD,
            GAP_CLOCKS  => GAP_CLOCKS
        )
        port map (
            clk_i          => clk_tx_i,
            rstn_i         => rst_tx_n_i,
            data_i         => data_i,
            data_valid_i   => data_valid_i,
            tx_o           => line_clean
        );

    ---------------------------------------------------------------------------
    -- Loopback error injector (inline on the TX output, clk_tx domain).  It sits
    -- between the child's clean serial line and tx_o: enabled via the (already
    -- crossed) ERR_CTRL / ERR_RATE / ERR_TRIG signals and reports single-shot
    -- completion back on err_done_tx which is pulse-crossed into sys_clk.  Because
    -- the child is always-on (no per-frame busy), single-shot injection can only
    -- arm at the streaming start; continuous injection (style=cont) is unaffected.
    ---------------------------------------------------------------------------
    i_err : entity work.error_inject
        generic map (
            BAUD_WIDTH => BAUD_WIDTH,
            N_BYTES    => 1 + N_DB + N_SB,   -- SFD + payload + seq (target window bytes 1..N_BYTES-1)
            LFSR_WIDTH => 32
        )
        port map (
            clk_i   => clk_tx_i,
            rst_n_i => rst_tx_n_i,
            baud_i  => baud_a,
            tx_i    => line_clean,
            busy_i  => busy_latch,
            out_o   => tx_o,
            en_i    => err_ctrl_a(0),
            cls_i   => err_ctrl_a(1),
            style_i => err_ctrl_a(2),
            trig_i  => err_trig_a,
            rate_i  => err_rate_a,
            done_o  => err_done_tx
        );

end architecture rtl;
