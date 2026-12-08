--------------------------------------------------------------------------------
-- ad9744_ctrl : self-contained AD9744 board controller.
--
-- Consumes a dac_clk **14-bit** data stream (the top-level slices the
-- `[31:18]` window out of the 48-bit sample `ad9744_stream_gen` produces; both
-- now run in the same dac_clk domain - no CDC FIFO is needed) and writes it
-- 1:1 to the AD9744 14-bit parallel data bus.  It owns:
--   * the dac_clk output stage, which holds the last value when the stream stops
--     (no free-running generator, no fabricated samples); it can launch the DB
--     bus on the RISING or FALLING dac_clk edge (DAC_DATA_EDGE, a half-period
--     shift) for source-synchronous alignment to the AD9744 CLK;
--   * the dac_clk IDELAY tap control (DAC_CLK_DELAY / DAC_CLK_DELAY_LD, 0..31
--     taps x ~78 ps) exposed for the top-level IDELAYE2 on the recovered clock;
--   * Cheby statistics (sys_clk) - the input data rate (samples/s) and the
--     sum/count of the 14-bit DAC word over a fixed ~10 Hz window (mean =
--     sum/count, host-derived); CNT/SUM are latched at each window boundary so
--     a slow UART read always sees a complete, bounded window.  The data
--     is now in dac_clk, so the counters run in dac_clk and the rate window is
--     `DAC_CLK_FREQ_HZ` (a generic, so it tracks the ADF4351 the host programs
--     even if that differs from the nominal); the results cross dac_clk ->
--     sys_clk for the register map;
--   * an ADF4351 3-wire SPI serializer (SPI_DATA / SPI_GO) so the FPGA programs
--     the DAC clock; and
--   * a colibri.frequency_counter measuring dac_clk vs sys_clk (DAC_CLK_FREQ).
--
-- The src_* stream is in dac_clk (same domain as the generator), so there is no
-- clock-domain crossing on the data path; only the published statistics window
-- and the STATUS bits cross back to sys_clk, and the RST pulse crosses sys_clk ->
-- dac_clk.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

library colibri;
use colibri.types.all;

entity ad9744_ctrl is
    generic (
        DAC_CLK_FREQ_HZ : integer := 210_000_000;    -- dac_clk freq, for the 1-s rate window
        DAC_REF_FREQ_HZ : integer := 200_000_000;    -- sys_clk ref, for the dac_clk freq counter
        SPI_WIDTH       : integer := 32;             -- ADF4351 register words
        -- SCLK prescaler: each SCLK half-period lasts SPI_DIV sys_clk cycles.
        -- The ADF4351 needs >= 25 ns CLK high AND low (t4/t5, max ~20 MHz SCLK)
        -- and >= 10 ns DATA setup/hold (t2/t3); at 200 MHz sys_clk, SPI_DIV = 10
        -- gives SCLK = 10 MHz (50 ns high + 50 ns low), well inside spec.  Small
        -- SPI_DIV (e.g. 1) keeps the old fast SCLK (sys_clk/2) - do NOT use it.
        SPI_DIV         : positive := 10
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- Data stream input (dac_clk), valid-only (no back-pressure): the output
        -- stage is a single register, so it takes a new sample every dac_clk
        -- cycle (a continuous 1:1 stream never backs up).  It is the 14-bit DAC
        -- word (two's complement, MSB = sign); the top level slices the [31:18]
        -- window out of the stream-generator's 48-bit sample.
        src_data_i   : in  std_logic_vector(13 downto 0);
        src_valid_i  : in  std_logic;

        -- DAC clock domain (ADF4351 REFCLK -> FMC CLK0_M2C -> FPGA)
        dac_clk_i    : in  std_logic;
        dac_rst_n_i  : in  std_logic;

        -- AD9744 parallel data output (14-bit two's complement input word)
        dac_data_o   : out std_logic_vector(13 downto 0);

        -- ADF4351 3-wire SPI (sys_clk)
        adf_sclk_o   : out std_logic;
        adf_data_o   : out std_logic;
        adf_le_o     : out std_logic;
        adf_ce_o     : out std_logic;

        -- Recovered dac_clk IDELAY tap control (sys_clk, for the top-level
        -- IDELAYE2 on the clock input): value (0..31) + load pulse.
        dac_clk_delay_o     : out std_logic_vector(4 downto 0);
        dac_clk_delay_ld_o  : out std_logic
    );
end entity ad9744_ctrl;

architecture rtl of ad9744_ctrl is
    constant c_SUM_WIDTH : integer := 96;   -- signed ~10 Hz window sum width
    constant c_DAC_WIDTH : integer := 14;   -- AD9744 data bus width (fixed, no generic)
    -- dac_clk cycles per ~10 Hz statistics window: the nominal dac_clk count for
    -- one 100 ms bucket.  CNT/SUM are computed over this fixed window (latched each
    -- boundary) so they stay bounded and never wrap, unlike a cumulative counter.
    constant c_WIN_CYCLES : integer := DAC_CLK_FREQ_HZ / 10;

    -- ---- register-map (sys_clk) outputs --------------------------------
    signal spi_data     : std_logic_vector(SPI_WIDTH-1 downto 0);
    signal spi_go       : std_logic;   -- 1-cycle pulse (SPI_GO_go_o)
    signal rst_cum      : std_logic;   -- 1-cycle pulse (RST_rst_o)
    signal dac_delay    : std_logic_vector(31 downto 0);  -- DAC_CLK_DELAY (rw)
    signal dac_delay_ld : std_logic;   -- 1-cycle pulse (DAC_CLK_DELAY_LD_ld_o)
    signal dac_data_edge : std_logic;  -- DAC_DATA_EDGE_sel_o (0=rising, 1=falling launch)

    -- DAC_DATA_EDGE (sys_clk) crossed into dac_clk (2-stage level) so the
    -- output-stage edge-mux select is settled in the dac_clk domain.
    signal dac_data_edge_src : std_logic_vector(0 downto 0);
    signal dac_data_edge_cc  : std_logic_vector(0 downto 0);

    -- ---- direct dac_clk data path (no CDC FIFO) ------------------------
    signal accepted      : std_logic;   -- sample actually delivered this cycle
    signal dac_data_q    : std_logic_vector(c_DAC_WIDTH-1 downto 0);   -- rising-edge launch
    signal dac_data_q_f  : std_logic_vector(c_DAC_WIDTH-1 downto 0);   -- falling-edge launch
    -- "stream active" level: set when samples are arriving, cleared a short
    -- time after they stop (so it is a stable, host-readable indication rather
    -- than an instantaneous data_valid pulse).
    signal stream_act_cnt : unsigned(20 downto 0);   -- ~10 ms timeout @ 210 MHz
    signal stream_active  : std_logic;

    -- ---- statistics (dac_clk) ----------------------------------------
    -- CNT/SUM are computed over a FIXED ~10 Hz window (c_WIN_CYCLES dac_clk
    -- cycles) and latched at each window boundary, so the host always reads a
    -- complete, bounded window and the 32-bit count never wraps.
    signal sec_cnt       : unsigned(31 downto 0) := (others => '0');
    signal cnt_1s        : unsigned(31 downto 0) := (others => '0');
    signal l_rate        : unsigned(31 downto 0) := (others => '0');  -- latched rate
    signal win_cnt       : unsigned(31 downto 0) := (others => '0');  -- cycles in current window
    signal cnt_win       : unsigned(31 downto 0) := (others => '0');  -- samples in current window
    signal sum_win       : signed(c_SUM_WIDTH-1 downto 0) := (others => '0');  -- sum in current window
    signal min_win       : signed(31 downto 0) := (others => '0');  -- running min (14-bit DAC word, sign-extended)
    signal max_win       : signed(31 downto 0) := (others => '0');  -- running max (14-bit DAC word, sign-extended)
    signal cnt_l         : unsigned(31 downto 0) := (others => '0');  -- latched window count (CNT)
    signal sum_l         : signed(c_SUM_WIDTH-1 downto 0) := (others => '0');  -- latched window sum (SUM)
    signal min_l         : signed(31 downto 0) := (others => '0');  -- latched window min (MIN)
    signal max_l         : signed(31 downto 0) := (others => '0');  -- latched window max (MAX)

    -- ---- CDC (sys_clk <-> dac_clk) for the statistics ------------------
    signal rst_cum_dac   : std_logic;   -- sys -> dac pulse
    signal rate_sys      : std_logic_vector(31 downto 0);
    signal cnt_sys       : std_logic_vector(31 downto 0);
    signal sum_sys       : std_logic_vector(c_SUM_WIDTH-1 downto 0);
    signal min_sys       : std_logic_vector(31 downto 0);
    signal max_sys       : std_logic_vector(31 downto 0);
    signal stream_src    : std_logic_vector(0 downto 0);   -- dac -> sys (level)
    signal stream_sync   : std_logic_vector(0 downto 0);
    signal stream_sys    : std_logic;

    -- ---- SPI serializer (sys_clk) ------------------------------------
    signal spi_active    : std_logic := '0';
    signal spi_bits      : integer range 0 to SPI_WIDTH := 0;
    signal spi_sr        : std_logic_vector(SPI_WIDTH-1 downto 0) := (others => '0');
    signal spi_phase     : std_logic := '0';
    signal spi_cnt       : integer   := 0;      -- SCLK half-period prescale counter (0..SPI_DIV-1)
    signal spi_busy      : std_logic := '0';
    signal le_cnt        : unsigned(2 downto 0) := (others => '0');

    -- ---- dac_clk frequency counter (sys_clk output) ------------------
    signal dac_freq_data : uns_array_t(0 to 0)(31 downto 0);
    signal dac_clk_freq  : std_logic_vector(31 downto 0);
begin

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.ad9744_ctrl_regs
        port map (
            rst_n_i   => rst_sys_n_i,
            clk_i     => clk_sys_i,
            wb_i      => wb_i,
            wb_o      => wb_o,

            RATE_i   => rate_sys,
            CNT_i    => cnt_sys,
            SUM_LO_i => sum_sys(31 downto 0),
            SUM_MID_i=> sum_sys(63 downto 32),
            SUM_HI_i => sum_sys(95 downto 64),
            MIN_i    => min_sys,
            MAX_i    => max_sys,

            RST_rst_o   => rst_cum,

            SPI_DATA_o => spi_data,
            SPI_GO_go_o=> spi_go,

            DAC_CLK_FREQ_i => dac_clk_freq,

            STATUS_stream_active_i => stream_sys,
            STATUS_spi_busy_i      => spi_busy,

            DAC_CLK_DELAY_o        => dac_delay,
            DAC_CLK_DELAY_LD_ld_o  => dac_delay_ld,

            DAC_DATA_EDGE_sel_o    => dac_data_edge
        );

    ---------------------------------------------------------------------------
    -- The incoming word is already the 14-bit DAC value: the top level slices
    -- the [31:18] window out of the stream-generator's 48-bit sample (the CORDIC
    -- value is 32-bit and sign-extended into the 48-bit field, so the top bits
    -- [47:34] are all sign-extension and must not be used directly).  There is
    -- therefore no further truncation in this module.
    ---------------------------------------------------------------------------
    accepted    <= src_valid_i;

    -- Stream-active level (dac_clk): assert on a sample, clear ~10 ms after the
    -- stream stops (a stable status for the host instead of a 1-cycle pulse).
    process (dac_clk_i)
    begin
        if rising_edge(dac_clk_i) then
            if dac_rst_n_i = '0' then
                stream_act_cnt <= (others => '0');
            else
                if accepted = '1' then
                    stream_act_cnt <= (others => '1');
                elsif stream_act_cnt /= 0 then
                    stream_act_cnt <= stream_act_cnt - 1;
                end if;
            end if;
        end if;
    end process;
    stream_active <= '1' when stream_act_cnt /= 0 else '0';

    -- DAC output stage (dac_clk) : present the 14-bit input word.  The AD9744
    -- reads the bus as OFFSET BINARY, but the incoming word is two's complement,
    -- so flip the data MSB (xor 1<<13 == add 0x2000 mod 2^14) to convert.  When
    -- the stream stops the output holds its last value.
    --
    -- The data can be launched on the RISING edge (`dac_data_q`, the default) or
    -- on the FALLING edge (`dac_data_q_f`, a half-period copy of the same word
    -- stream), selected by DAC_DATA_EDGE.  The falling-edge launch is a pure
    -- half-period phase shift (no word offset, because it re-registers the
    -- already-latched rising-edge value half a cycle later).  Combined with the
    -- dac_clk IDELAY this covers the full 0..360 deg of alignment to the AD9744
    -- CLK.
    process (dac_clk_i)
    begin
        if rising_edge(dac_clk_i) then
            if dac_rst_n_i = '0' then
                dac_data_q <= (others => '0');
            else
                if src_valid_i = '1' then
                    dac_data_q <= src_data_i xor "10000000000000";
                end if;
            end if;
        end if;
    end process;

    -- Falling-edge launch register: a half-cycle-delayed copy of dac_data_q.
    process (dac_clk_i)
    begin
        if falling_edge(dac_clk_i) then
            if dac_rst_n_i = '0' then
                dac_data_q_f <= (others => '0');
            else
                dac_data_q_f <= dac_data_q;
            end if;
        end if;
    end process;

    -- Cross DAC_DATA_EDGE (sys_clk) into dac_clk so the edge-mux select is
    -- settled in the DAC domain (level, 2-stage).  It is a slow config bit, but
    -- it must not be used directly as an async select in the dac_clk output.
    dac_data_edge_src(0) <= dac_data_edge;
    i_dac_data_edge_sync : entity colibri.synchro
        generic map (
            g_DATA_LENGTH => 1,
            g_NUM_STAGES  => 2
        )
        port map (
            clk_i   => dac_clk_i,
            reset_i => not dac_rst_n_i,
            data_i  => dac_data_edge_src,
            data_o  => dac_data_edge_cc
        );

    dac_data_o <= dac_data_q when (dac_data_edge_cc(0) = '0') else dac_data_q_f;

    ---------------------------------------------------------------------------
    -- Statistics engine (dac_clk): data rate (samples/s, 1-s window) and the
    -- sum/count of the 14-bit DAC word over a fixed ~10 Hz window (mean =
    -- sum/count, host-derived).  CNT/SUM are latched at each window boundary so
    -- the host always reads a complete, bounded window (c_WIN_CYCLES = ~100 ms).
    -- The 32-bit count holds at most c_WIN_CYCLES samples, so it never wraps --
    -- unlike a cumulative counter (which was 32-bit and wrapped every ~20 s at
    -- 210 MSPS, corrupting the long-term mean).  No std (no squarer / sqrt).
    --
    -- The rate window is `DAC_CLK_FREQ_HZ` dac_clk cycles (= 1 s at the nominal
    -- dac_clk); if the actual ADF4351 clock is programmed differently the
    -- reported rate is off by the same ratio (documented trade-off of a generic
    -- instead of a hard-coded frequency).
    ---------------------------------------------------------------------------
    process (dac_clk_i)
        variable vcnt_1s : unsigned(31 downto 0);
        variable vwin    : unsigned(31 downto 0);
        variable vcnt    : unsigned(31 downto 0);
        variable vsum    : signed(c_SUM_WIDTH-1 downto 0);
        variable vmin    : signed(31 downto 0);
        variable vmax    : signed(31 downto 0);
    begin
        if rising_edge(dac_clk_i) then
            if dac_rst_n_i = '0' then
                sec_cnt  <= (others => '0');
                cnt_1s   <= (others => '0');
                l_rate   <= (others => '0');
                win_cnt  <= (others => '0');
                cnt_win  <= (others => '0');
                sum_win  <= (others => '0');
                min_win  <= (others => '0');
                max_win  <= (others => '0');
                cnt_l    <= (others => '0');
                sum_l    <= (others => '0');
                min_l    <= (others => '0');
                max_l    <= (others => '0');
            else
                -- work from the current state
                vcnt_1s := cnt_1s;
                vwin     := win_cnt;
                vcnt     := cnt_win;
                vsum     := sum_win;
                vmin     := min_win;
                vmax     := max_win;

                -- accept a sample (that the stage actually took), so the window
                -- boundary includes this cycle's sample in the window it closes.
                -- The min/max are over the 14-bit DAC word (sign-extended) and
                -- are only meaningful once a sample has been accepted in the
                -- current window, so they are seeded on the first sample.
                if accepted = '1' then
                    vcnt_1s := vcnt_1s + 1;
                    vcnt    := vcnt + 1;
                    vsum    := vsum + resize(signed(src_data_i), c_SUM_WIDTH);
                    if vcnt = 1 then
                        vmin := resize(signed(src_data_i), 32);
                        vmax := resize(signed(src_data_i), 32);
                    else
                        if signed(src_data_i) < vmin then
                            vmin := resize(signed(src_data_i), 32);
                        end if;
                        if signed(src_data_i) > vmax then
                            vmax := resize(signed(src_data_i), 32);
                        end if;
                    end if;
                end if;

                -- 1-second boundary: latch the completed rate bucket, then reset it.
                if sec_cnt = to_unsigned(DAC_CLK_FREQ_HZ-1, sec_cnt'length) then
                    l_rate   <= vcnt_1s;
                    vcnt_1s  := (others => '0');
                    sec_cnt  <= (others => '0');
                else
                    sec_cnt <= sec_cnt + 1;
                end if;

                -- ~10 Hz window boundary: publish the completed window into the
                -- CNT/SUM/MIN/MAX registers, then start the next (this cycle's
                -- sample, if accepted, already went into the closing window above).
                if vwin = to_unsigned(c_WIN_CYCLES-1, win_cnt'length) then
                    cnt_l    <= vcnt;
                    sum_l    <= vsum;
                    min_l    <= vmin;
                    max_l    <= vmax;
                    vwin     := (others => '0');
                    vcnt     := (others => '0');
                    vsum     := (others => '0');
                    vmin     := (others => '0');
                    vmax     := (others => '0');
                else
                    vwin := vwin + 1;
                end if;

                cnt_1s  <= vcnt_1s;
                win_cnt <= vwin;
                cnt_win <= vcnt;
                sum_win <= vsum;
                min_win <= vmin;
                max_win <= vmax;

                -- statistics reset (RST pulse): clear the in-flight window and the
                -- published value, so a post-reset read returns 0 until the first
                -- window completes.  The window auto-publishes at ~10 Hz, so a slow
                -- UART read never races.
                if rst_cum_dac = '1' then
                    win_cnt <= (others => '0');
                    cnt_win <= (others => '0');
                    sum_win <= (others => '0');
                    min_win <= (others => '0');
                    max_win <= (others => '0');
                    cnt_l   <= (others => '0');
                    sum_l   <= (others => '0');
                    min_l   <= (others => '0');
                    max_l   <= (others => '0');
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Statistics CDC : RST (sys_clk pulse) -> dac_clk; the latched rate, the last
    -- completed ~10 Hz window (CNT/SUM) and the stream_active status cross
    -- dac_clk -> sys_clk (level, 2-stage).  Because CNT/SUM only change at the
    -- ~10 Hz window boundary and RATE only re-latches once per second, the
    -- multi-bit crossing is free of a mid-word race in practice (the published
    -- value stays stable for many clocks between boundaries).
    ---------------------------------------------------------------------------
    i_rst_cc : entity colibri.synchro_pulse
        generic map (g_NUM_STAGES => 2)
        port map (
            src_clk_i => clk_sys_i, dst_clk_i => dac_clk_i,
            pulse_i   => rst_cum, pulse_o => rst_cum_dac
        );

    i_rate_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_rate), data_o => rate_sys
        );

    i_cnt_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(cnt_l), data_o => cnt_sys
        );

    i_sum_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => c_SUM_WIDTH, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(sum_l), data_o => sum_sys
        );

    i_min_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(min_l), data_o => min_sys
        );

    i_max_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(max_l), data_o => max_sys
        );

    stream_src(0) <= stream_active;
    i_stream_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 1, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => stream_src, data_o => stream_sync
        );
    stream_sys <= stream_sync(0);

    ---------------------------------------------------------------------------
    -- ADF4351 SPI serializer : shifts SPI_DATA out MSB-first on adf_sclk/
    -- adf_data, holds LE low during the transfer and strokes it high to latch
    -- the register, and holds CE high.  The host computes the ADF4351 register
    -- values (SPI_DATA = data + register address in the low bits).
    ---------------------------------------------------------------------------
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                spi_active <= '0';
                spi_bits   <= 0;
                spi_sr     <= (others => '0');
                spi_phase  <= '0';
                spi_cnt    <= 0;
                adf_sclk_o <= '0';
                adf_data_o <= '0';
                adf_le_o   <= '0';
                adf_ce_o   <= '0';
                le_cnt     <= (others => '0');
            else
                adf_ce_o <= '1';

                -- LE latch-pulse down-counter (holds LE high a few cycles)
                if le_cnt /= 0 then
                    le_cnt   <= le_cnt - 1;
                    adf_le_o <= '1';
                    if le_cnt = 1 then
                        adf_le_o <= '0';
                    end if;
                end if;

                if spi_active = '0' then
                    adf_sclk_o <= '0';
                    adf_data_o <= '0';     -- idle: keep DATA low between transactions
                    spi_cnt    <= 0;
                    if le_cnt = 0 then
                        adf_le_o <= '0';
                    end if;
                    if spi_go = '1' then
                        spi_sr     <= spi_data;
                        spi_bits   <= SPI_WIDTH;
                        spi_phase  <= '1';                     -- start in LOW phase (data setup)
                        spi_cnt    <= 0;
                        spi_active <= '1';
                        adf_data_o <= spi_data(SPI_WIDTH-1);   -- MSB first
                    end if;
                else
                    -- SPI_DIV prescaler: each SCLK half-phase lasts SPI_DIV
                    -- sys_clk cycles, so SCLK = sys_clk / (2*SPI_DIV) with
                    -- >= 25 ns high AND low (ADF4351 t4/t5).
                    if spi_phase = '1' then
                        -- LOW phase (SCLK=0): hold DATA; the ADF4351 samples on the
                        -- NEXT rising edge, so DATA setup = SPI_DIV cycles (t2).
                        if spi_cnt = SPI_DIV - 1 then
                            spi_phase  <= '0';                 -- enter HIGH (SCLK rising edge)
                            spi_cnt    <= 0;
                            adf_sclk_o <= '1';
                        else
                            spi_cnt <= spi_cnt + 1;
                        end if;
                    else
                        -- HIGH phase (SCLK=1): the ADF4351 latched DATA on the rising
                        -- edge; it must hold through this phase (t3 = SPI_DIV cycles),
                        -- then we shift the next bit (or finish) at the falling edge.
                        if spi_cnt = SPI_DIV - 1 then
                            spi_cnt <= 0;
                            if spi_bits = 1 then
                                -- last bit latched: end the transfer, stroke LE.
                                spi_active <= '0';
                                adf_sclk_o <= '0';
                                adf_le_o   <= '1';
                                le_cnt     <= "101";           -- LE high ~25 ns (ADF4351 t7 >= 20 ns)
                            else
                                -- present the next bit at the SCLK falling edge, then
                                -- hold it through the next LOW phase (>= t2 setup).
                                spi_bits   <= spi_bits - 1;
                                adf_data_o <= spi_sr(SPI_WIDTH-2);
                                spi_sr     <= spi_sr(SPI_WIDTH-2 downto 0) & '0';
                                spi_phase  <= '1';
                                adf_sclk_o <= '0';
                            end if;
                        else
                            spi_cnt <= spi_cnt + 1;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- Busy while a transaction is in progress OR the LE latch pulse is still
    -- running, so a host polling STATUS.spi_busy never re-triggers mid-pulse.
    spi_busy <= '1' when (spi_active = '1' or le_cnt /= 0) else '0';

    ---------------------------------------------------------------------------
    -- DAC-clock frequency counter : measures dac_clk against sys_clk.
    -- freq_data_o is in the reference (sys_clk) domain, so it can be fed to the
    -- register map directly (no extra CDC).
    ---------------------------------------------------------------------------
    i_freq : entity colibri.frequency_counter
        generic map (
            g_CLK_REF_FREQ_HZ => DAC_REF_FREQ_HZ,
            g_NUM_CLOCKS      => 1,
            g_DATA_WIDTH      => 32,
            g_SAMPLE_FREQ_HZ  => 16
        )
        port map (
            clk_ref_i    => clk_sys_i,
            reset_i      => not rst_sys_n_i,
            clk_meas_i(0)=> dac_clk_i,
            freq_data_o  => dac_freq_data,
            freq_valid_o => open
        );

    dac_clk_freq <= std_logic_vector(dac_freq_data(0));

    -- Expose the IDELAY tap for the top-level dac_clk clock path (the low 5
    -- bits are the IDELAYE2 tap count 0..31; the autoclear LD pulse is passed
    -- through unchanged).
    dac_clk_delay_o    <= dac_delay(4 downto 0);
    dac_clk_delay_ld_o <= dac_delay_ld;

end architecture rtl;
