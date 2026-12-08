--------------------------------------------------------------------------------
-- link_stats : statistics on the received 48-bit payload (self-contained).
--
-- This is the whole RX-side statistics module in one entity: the Cheby Wishbone
-- register slave (`link_stats_regs`, sys_clk) together with the statistics
-- engine.  It consumes ONLY the RX data plane from `uart_frame_rx` (sys_clk):
-- the 48-bit payload `data_i` (treated as a signed integer) and the one-cycle
-- `data_valid_i` pulse, and it is entirely in sys_clk, so it needs no CDC.  It is
-- a purely passive observer -- there are no other links back to the RX module.
--
-- What it computes, per 48-bit signed sample (one received frame):
--   * data rate  = number of samples in the last completed 1-second window
--     (frames/s), exposed as CNT_1S.
--   * average / min / max / standard deviation, computed TWICE:
--       -- the "last-second" window  (_1S) : a fixed 1-second bucket, latched at
--          each 1-second boundary, then restarted.
--       -- the "cumulative" window    (_CUM): accumulates from reset until the
--          software RST pulse.
--   The engine produces the raw statistics (count, min, max, sum, sum-of-squares)
--   as wide accumulators; the host derives average and standard deviation from
--   them (avg = sum/count, std = sqrt(sum_sq/count - avg^2)).
--
-- Timing note: the square of a 48-bit signed value is a 96-bit quantity and a
-- single-cycle 48x48 multiply + 128-bit accumulate is far too slow for the 200 MHz
-- sys_clk.  Because frames are hundreds of sys_clk cycles apart (the link is
-- byte-framed and the baud is bounded by the 8x oversampler), the square is
-- computed by a small multi-cycle shift-and-add multiplier (SQ_X/SQ_SHIFT/SQ_ACC),
-- one bit per cycle, so no single cycle holds more than a 96-bit add.  The 96/128-
-- bit sum/sum-sq accumulators are therefore wide enough that the 1-second window
-- never overflows; the cumulative window wraps only after an extreme run (sum past
-- 2^95, sum-sq past 2^128), which is accepted for this monitoring block.
--
-- MIN / MAX are the signed 48-bit value sign-extended to 64 bits (LO/HI pairs).
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

entity link_stats is
    generic (
        DATA_WIDTH  : integer := 48;           -- payload width (48-bit signed)
        CLK_FREQ_HZ : integer := 200_000_000   -- sys_clk frequency, for the 1-s window
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- RX data plane (sys_clk) : 48-bit signed payload + one-cycle valid pulse
        data_i       : in  std_logic_vector(DATA_WIDTH-1 downto 0);
        data_valid_i : in  std_logic
    );
end entity link_stats;

architecture rtl of link_stats is
    constant SUM_WIDTH   : integer := 96;    -- signed accumulator (3x 32-bit words)
    constant SUMSQ_WIDTH : integer := 128;   -- unsigned accumulator (4x 32-bit words)

    -- init sentinels for the signed 48-bit min/max:
    --   MIN starts at the most-positive value (any sample is smaller -> updates)
    --   MAX starts at the most-negative value (any sample is larger  -> updates)
    constant C_MIN_INIT : signed(DATA_WIDTH-1 downto 0) := x"7FFF_FFFF_FFFF";
    constant C_MAX_INIT : signed(DATA_WIDTH-1 downto 0) := x"8000_0000_0000";

    -- 1-second window timer (sys_clk cycles)
    signal sec_cnt : unsigned(31 downto 0) := (others => '0');

    -- per-second (live) statistics
    signal cnt_1s    : unsigned(31 downto 0)          := (others => '0');
    signal min_1s    : signed(DATA_WIDTH-1 downto 0)  := C_MIN_INIT;
    signal max_1s    : signed(DATA_WIDTH-1 downto 0)  := C_MAX_INIT;
    signal sum_1s    : signed(SUM_WIDTH-1 downto 0)   := (others => '0');
    signal sumsq_1s  : unsigned(SUMSQ_WIDTH-1 downto 0) := (others => '0');

    -- per-second (latched at the second boundary) -> exposed to the map
    signal l_cnt_1s   : unsigned(31 downto 0)          := (others => '0');
    signal l_min_1s   : signed(63 downto 0)            := (others => '0');
    signal l_max_1s   : signed(63 downto 0)            := (others => '0');
    signal l_sum_1s   : signed(SUM_WIDTH-1 downto 0)   := (others => '0');
    signal l_sumsq_1s : unsigned(SUMSQ_WIDTH-1 downto 0) := (others => '0');

    -- cumulative (live, reset by RST) statistics
    signal cnt_cum    : unsigned(31 downto 0)          := (others => '0');
    signal min_cum    : signed(DATA_WIDTH-1 downto 0)  := C_MIN_INIT;
    signal max_cum    : signed(DATA_WIDTH-1 downto 0)  := C_MAX_INIT;
    signal sum_cum    : signed(SUM_WIDTH-1 downto 0)   := (others => '0');
    signal sumsq_cum  : unsigned(SUMSQ_WIDTH-1 downto 0) := (others => '0');

    -- 64-bit sign-extended form of the cumulative min/max for the LO/HI registers
    signal min_cum_64 : std_logic_vector(63 downto 0);
    signal max_cum_64 : std_logic_vector(63 downto 0);

    signal rst_cum : std_logic;    -- 1-cycle pulse from RST_rst_o: clear cumulative stats
    signal snap    : std_logic;    -- 1-cycle pulse from SNAP_snap_o: request a cumulative snapshot
    signal snap_pending : std_logic := '0';  -- a SNAP was requested; latch once the squarer is idle

    -- cumulative snapshot (s_*) : the exposed cumulative registers return this frozen
    -- copy, latched atomically on one clock edge once a `SNAP` is pending and the
    -- squarer is idle (see the snapshot block below).  This makes a multi-register
    -- read of the ongoing cumulative window consistent (no read race): the live
    -- accumulators keep running; `snap` just freezes a coherent picture of them.
    signal s_cnt_cum   : unsigned(31 downto 0)          := (others => '0');
    signal s_min_cum   : signed(DATA_WIDTH-1 downto 0)  := C_MIN_INIT;
    signal s_max_cum   : signed(DATA_WIDTH-1 downto 0)  := C_MAX_INIT;
    signal s_sum_cum   : signed(SUM_WIDTH-1 downto 0)   := (others => '0');
    signal s_sumsq_cum : unsigned(SUMSQ_WIDTH-1 downto 0) := (others => '0');

    -- multi-cycle (shift-and-add) squarer : computes data_i * data_i over 48 cycles
    type t_sq_state is (SQ_IDLE, SQ_RUN, SQ_ADD);
    signal sq_state : t_sq_state := SQ_IDLE;
    signal sq_iter  : unsigned(5 downto 0) := (others => '0');
    signal sq_x     : unsigned(DATA_WIDTH-1 downto 0) := (others => '0');  -- multiplier bit-scan
    signal sq_shift : unsigned(SUM_WIDTH-1 downto 0)  := (others => '0');  -- multiplicand, <<= each cycle
    signal sq_acc   : unsigned(SUM_WIDTH-1 downto 0)  := (others => '0');  -- running product
begin

    ---------------------------------------------------------------------------
    -- Statistics engine (sys_clk)
    ---------------------------------------------------------------------------
    process (clk_sys_i)
        variable s     : signed(DATA_WIDTH-1 downto 0);       -- current sample (signed)
        variable sq_mag : unsigned(DATA_WIDTH-1 downto 0);    -- |s| (for the squarer)
        variable sq_w  : unsigned(SUMSQ_WIDTH-1 downto 0);    -- s*s widened to SUMSQ_WIDTH

        variable vcnt_1s   : unsigned(31 downto 0);
        variable vmin_1s   : signed(DATA_WIDTH-1 downto 0);
        variable vmax_1s   : signed(DATA_WIDTH-1 downto 0);
        variable vsum_1s   : signed(SUM_WIDTH-1 downto 0);
        variable vcnt_cum  : unsigned(31 downto 0);
        variable vmin_cum  : signed(DATA_WIDTH-1 downto 0);
        variable vmax_cum  : signed(DATA_WIDTH-1 downto 0);
        variable vsum_cum  : signed(SUM_WIDTH-1 downto 0);
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                sec_cnt    <= (others => '0');
                cnt_1s     <= (others => '0');
                min_1s     <= C_MIN_INIT;
                max_1s     <= C_MAX_INIT;
                sum_1s     <= (others => '0');
                sumsq_1s   <= (others => '0');
                l_cnt_1s   <= (others => '0');
                l_min_1s   <= (others => '0');
                l_max_1s   <= (others => '0');
                l_sum_1s   <= (others => '0');
                l_sumsq_1s <= (others => '0');
                cnt_cum    <= (others => '0');
                min_cum    <= C_MIN_INIT;
                max_cum    <= C_MAX_INIT;
                sum_cum    <= (others => '0');
                sumsq_cum  <= (others => '0');
                s_cnt_cum  <= (others => '0');
                s_min_cum  <= C_MIN_INIT;
                s_max_cum  <= C_MAX_INIT;
                s_sum_cum  <= (others => '0');
                s_sumsq_cum <= (others => '0');
                sq_state   <= SQ_IDLE;
                sq_iter    <= (others => '0');
                sq_x       <= (others => '0');
                sq_shift   <= (others => '0');
                sq_acc     <= (others => '0');
                snap_pending <= '0';
            else
                -- start from the current state
                vcnt_1s  := cnt_1s;   vmin_1s  := min_1s;   vmax_1s  := max_1s;
                vsum_1s  := sum_1s;
                vcnt_cum := cnt_cum;  vmin_cum := min_cum;  vmax_cum := max_cum;
                vsum_cum := sum_cum;

                -- 1-second boundary: latch the completed bucket, then restart it.
                if sec_cnt = to_unsigned(CLK_FREQ_HZ-1, sec_cnt'length) then
                    l_cnt_1s   <= vcnt_1s;
                    l_min_1s   <= resize(vmin_1s, 64);
                    l_max_1s   <= resize(vmax_1s, 64);
                    l_sum_1s   <= vsum_1s;
                    l_sumsq_1s <= sumsq_1s;
                    vcnt_1s    := (others => '0');
                    vmin_1s    := C_MIN_INIT;
                    vmax_1s    := C_MAX_INIT;
                    vsum_1s    := (others => '0');
                    sumsq_1s   <= (others => '0');
                    sec_cnt    <= (others => '0');
                else
                    sec_cnt <= sec_cnt + 1;
                end if;

                -- cumulative reset (software RST pulse); keeps the 1-s window running.
                -- Also clear the snapshot and drop any pending SNAP, so a post-reset
                -- read (without a SNAP) is clean and no stale snapshot is latched.
                if rst_cum = '1' then
                    vcnt_cum   := (others => '0');
                    vmin_cum   := C_MIN_INIT;
                    vmax_cum   := C_MAX_INIT;
                    vsum_cum   := (others => '0');
                    sumsq_cum  <= (others => '0');
                    s_cnt_cum  <= (others => '0');
                    s_min_cum  <= C_MIN_INIT;
                    s_max_cum  <= C_MAX_INIT;
                    s_sum_cum  <= (others => '0');
                    s_sumsq_cum <= (others => '0');
                    snap_pending <= '0';
                end if;

                -- atomic snapshot of the cumulative window.  A write to SNAP freezes the
                -- cumulative accumulators into the s_* shadow, so the host can read
                -- CNT_CUM/MIN_CUM/MAX_CUM/SUM_CUM/SUMSQ_CUM consistently (instead of the
                -- live values racing over the slow UART).  The live accumulators keep
                -- running.  The latch is DEFERRED until the squarer is idle and no sample
                -- is arriving, because a sample's square is committed 48 cycles AFTER its
                -- capture (SQ_ADD): latching while a square is in flight would leave sumsq
                -- one sample behind count/sum -- a tiny non-zero `std` on a constant
                -- stream.  Latching only when quiescent keeps all five accumulators
                -- mutually consistent.
                if snap = '1' then
                    snap_pending <= '1';
                end if;
                if snap_pending = '1' and sq_state = SQ_IDLE
                   and data_valid_i = '0' and rst_cum = '0' then
                    s_cnt_cum   <= cnt_cum;
                    s_min_cum   <= min_cum;
                    s_max_cum   <= max_cum;
                    s_sum_cum   <= sum_cum;
                    s_sumsq_cum <= sumsq_cum;
                    snap_pending <= '0';
                end if;

                -- sample capture: count/min/max/sum in the sample cycle, and kick off
                -- the multi-cycle squarer (only when idle -- frames are hundreds of
                -- sys_clk cycles apart, so a square always finishes before the next).
                if sq_state = SQ_IDLE and data_valid_i = '1' then
                    s := signed(data_i);
                    vcnt_1s  := vcnt_1s + 1;
                    vcnt_cum := vcnt_cum + 1;
                    if s < vmin_1s then vmin_1s := s; end if;
                    if s > vmax_1s then vmax_1s := s; end if;
                    if s < vmin_cum then vmin_cum := s; end if;
                    if s > vmax_cum then vmax_cum := s; end if;
                    vsum_1s  := vsum_1s + resize(s, SUM_WIDTH);
                    vsum_cum := vsum_cum + resize(s, SUM_WIDTH);
                    -- square the MAGNITUDE so s*s is correct for negative samples
                    -- too (using |s| keeps the shift-add in non-negative arithmetic;
                    -- |s^2| = s^2 and it always fits in < 2^96).
                    if s < 0 then
                        sq_mag := unsigned(not data_i) + 1;  -- two's complement |s|
                    else
                        sq_mag := unsigned(data_i);
                    end if;
                    sq_x     <= sq_mag;
                    sq_shift <= resize(sq_mag, SUM_WIDTH);
                    sq_acc   <= (others => '0');
                    sq_iter  <= (others => '0');
                    sq_state <= SQ_RUN;
                end if;

                -- multi-cycle shift-and-add squarer (one bit per cycle, 48 cycles).
                case sq_state is
                    when SQ_RUN =>
                        if sq_x(0) = '1' then
                            sq_acc <= sq_acc + sq_shift;
                        end if;
                        sq_x     <= '0' & sq_x(DATA_WIDTH-1 downto 1);
                        sq_shift <= sq_shift(SUM_WIDTH-2 downto 0) & '0';
                        if sq_iter = 47 then
                            sq_state <= SQ_ADD;
                            sq_iter  <= (others => '0');
                        else
                            sq_iter <= sq_iter + 1;
                        end if;

                    when SQ_ADD =>
                        -- commit s*s (now settled in sq_acc) into both sum-sq banks.
                        -- If a 1-second boundary or the cumulative RST fired this
                        -- cycle, the bank is being cleared this cycle (that reset is
                        -- applied afterwards), so skip the add to avoid reviving the
                        -- just-cleared accumulator with the pre-reset value.
                        if sec_cnt /= to_unsigned(CLK_FREQ_HZ-1, sec_cnt'length)
                           and rst_cum /= '1' then
                            sq_w := resize(sq_acc, SUMSQ_WIDTH);
                            sumsq_1s  <= sumsq_1s + sq_w;
                            sumsq_cum <= sumsq_cum + sq_w;
                        end if;
                        sq_state <= SQ_IDLE;

                    when others =>
                        null;   -- SQ_IDLE: wait for a sample (the capture block starts SQ_RUN)
                end case;

                -- commit the count/min/max/sum updates
                cnt_1s  <= vcnt_1s;   min_1s  <= vmin_1s;   max_1s  <= vmax_1s;
                sum_1s  <= vsum_1s;
                cnt_cum <= vcnt_cum;  min_cum <= vmin_cum;  max_cum <= vmax_cum;
                sum_cum <= vsum_cum;
            end if;
        end if;
    end process;

    -- 64-bit sign-extended forms of the cumulative (snapshot) min/max, for the LO/HI
    -- registers -- read from the latched copy so a read is consistent.
    min_cum_64 <= std_logic_vector(resize(s_min_cum, 64));
    max_cum_64 <= std_logic_vector(resize(s_max_cum, 64));

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.link_stats_regs
        port map (
            rst_n_i   => rst_sys_n_i,
            clk_i     => clk_sys_i,
            wb_i      => wb_i,
            wb_o      => wb_o,

            RST_rst_o  => rst_cum,
            SNAP_snap_o => snap,

            -- last-second window (latched each 1-second boundary)
            CNT_1S_i         => std_logic_vector(l_cnt_1s),
            MIN_1S_LO_i      => std_logic_vector(l_min_1s(31 downto 0)),
            MIN_1S_HI_i      => std_logic_vector(l_min_1s(63 downto 32)),
            MAX_1S_LO_i      => std_logic_vector(l_max_1s(31 downto 0)),
            MAX_1S_HI_i      => std_logic_vector(l_max_1s(63 downto 32)),
            SUM_1S_LO_i      => std_logic_vector(l_sum_1s(31 downto 0)),
            SUM_1S_MID_i     => std_logic_vector(l_sum_1s(63 downto 32)),
            SUM_1S_HI_i      => std_logic_vector(l_sum_1s(95 downto 64)),
            SUMSQ_1S_LO_i    => std_logic_vector(l_sumsq_1s(31 downto 0)),
            SUMSQ_1S_MID_i   => std_logic_vector(l_sumsq_1s(63 downto 32)),
            SUMSQ_1S_HI_i    => std_logic_vector(l_sumsq_1s(95 downto 64)),
            SUMSQ_1S_VHI_i   => std_logic_vector(l_sumsq_1s(127 downto 96)),

            -- cumulative window (the latched SNAP snapshot; reset by RST)
            CNT_CUM_i        => std_logic_vector(s_cnt_cum),
            MIN_CUM_LO_i     => min_cum_64(31 downto 0),
            MIN_CUM_HI_i     => min_cum_64(63 downto 32),
            MAX_CUM_LO_i     => max_cum_64(31 downto 0),
            MAX_CUM_HI_i     => max_cum_64(63 downto 32),
            SUM_CUM_LO_i     => std_logic_vector(s_sum_cum(31 downto 0)),
            SUM_CUM_MID_i    => std_logic_vector(s_sum_cum(63 downto 32)),
            SUM_CUM_HI_i     => std_logic_vector(s_sum_cum(95 downto 64)),
            SUMSQ_CUM_LO_i   => std_logic_vector(s_sumsq_cum(31 downto 0)),
            SUMSQ_CUM_MID_i  => std_logic_vector(s_sumsq_cum(63 downto 32)),
            SUMSQ_CUM_HI_i   => std_logic_vector(s_sumsq_cum(95 downto 64)),
            SUMSQ_CUM_VHI_i  => std_logic_vector(s_sumsq_cum(127 downto 96))
        );

end architecture rtl;
