--------------------------------------------------------------------------------
-- ad9744_stream_gen : dac_clk data-stream driver for the AD9744.
--
-- This is the SAMPLE SOURCE for `ad9744_ctrl`.  It owns its Cheby Wishbone
-- register slave (`ad9744_stream_gen_regs`, sys_clk) and the **dac_clk** waveform
-- datapath, and drives `ad9744_ctrl.src_data_i` / `src_valid_i` in the dac_clk
-- domain (valid-only, no back-pressure).  Unlike `signal_gen` (clk_tx, one
-- sample per frame) this module emits on every dac_clk cycle (the full DAC rate,
-- ~210 MSPS) and lives entirely in dac_clk, so the stream is not capped by the
-- 200 MHz sys_clk.
--
-- It is a **free-running sine generator**: it always streams
-- `AMPL * sin(phase) + DC` (one sample per dac_clk cycle).  There is no enable /
-- mode control and no standalone DC or manual modes -- the only host control is
-- the waveform configuration (FREQ, AMPL seed, DC offset), a datapath RST and a
-- FREQ_SEL source select.  The DC register is the sine's DC offset (the
-- `sine --offset` host option), so a constant level is obtained by setting the
-- frequency to 0 (phase never advances) with the wanted level in DC.
--
-- Frequency source: FREQ (a 32-bit phase increment, host-computed) is the
-- legacy path; FREQ_SEL.sel = 1 instead selects the external 48-bit `freq_ext_i`
-- code, which is linear (0 -> 0 Hz, 0xFFFFFFFFFFFF -> FREQ_RF Hz) and is
-- converted to a phase increment in sys_clk.  OFFSET_LO/OFFSET_HI (48-bit
-- unsigned, sys_clk) are added to `freq_ext_i` before that conversion
-- (wrapping mod 2^48), so the host can bias the link-follow frequency setpoint.
-- The phase accumulator is wider than
-- the CORDIC z word (PHASE_WIDTH >> CORDIC_WIDTH), so a small freq_ext still
-- advances the low fractional bits and produces a genuinely low output frequency
-- rather than being truncated to 0 (a sub-LSB frequency is represented down to
-- dac_clk/2^PHASE_WIDTH).  The DAC emits a clean sine only below the dac_clk
-- Nyquist: f < dac_clk/2 (105 MHz at 210 MSPS, ~0.298 x the FREQ_RF
-- full-scale).  A code putting f above that aliases to the mirror tone
-- (dac_clk - f), and f >= dac_clk also wraps the PHASE_WIDTH phase increment.
--
-- The sample is a 48-bit signed value (bit 47 = sign); `ad9744_ctrl` truncates
-- it to the top 14 bits for the DAC.  The sine uses the pipelined general-cores
-- `gc_cordic_top` (ROTATE/CIRCULAR) with the amplitude folded into the CORDIC x0
-- seed (host writes AMPL = amplitude / K, K ~= 1.6467), so there is no gain
-- multiply or ROM on the datapath.  The CORDIC is fed on every cycle so its
-- pipeline stays full and the sine sample rate is dac_clk (~210 MSPS) - the
-- full DAC clock, not throttled by the latency.
--
-- Register/CDC: the register map is in sys_clk (the UART/host domain); the config
-- (freq, amplitude seed, dc offset) crosses sys_clk -> dac_clk with the existing
-- `colibri.synchro` level pattern, RST crosses with `colibri.synchro_pulse`.
-- dac_clk is already an asynchronous clock group (see constraints/*.xdc), so no
-- new set_clock_groups / XDC entry is required.  There is no status (the stream
-- is always on; `ad9744_ctrl` reports RATE / mean independently).
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;
use work.board_config_pkg.all;

library colibri;

entity ad9744_stream_gen is
    generic (
        DATA_WIDTH      : integer := 48;
        -- Phase-accumulator width.  Wider than the CORDIC z word so a small phase
        -- increment still advances the low fractional bits and produces a genuinely
        -- low output frequency instead of being truncated to 0.  The CORDIC is fed
        -- the top CORDIC_WIDTH bits (phase-truncation), so its 32-bit z input is
        -- unchanged.
        PHASE_WIDTH     : integer := 48;
        CORDIC_WIDTH    : integer := 32;    -- gc_cordic_top data width (amplitude seed)
        CORDIC_ITERS    : integer := 24;    -- CORDIC pipeline stages
        -- dac_clk sample rate (Hz), used to map the 48-bit frequency code to a
        -- phase increment.  Should match the ADF4351 the host programmes.
        DAC_CLK_FREQ_HZ : integer := 210_000_000;
        -- Full-scale frequency of the 48-bit external code: 0xFFFFFFFFFFFF -> FREQ_RF Hz.
        -- Default comes from the generated board_config_pkg (config.yml: freq_rf) so it
        -- can't diverge from the host-tool frequency display.
        FREQ_RF     : integer := C_FREQ_RF
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- External 48-bit frequency code (sys_clk domain): linear, 0 -> 0 Hz,
        -- 0xFFFFFFFFFFFF -> FREQ_RF Hz.  Used when FREQ_SEL.sel = 1.
        freq_ext_i  : in  std_logic_vector(47 downto 0);

        -- Waveform datapath domain (dac_clk, ADF4351 REFCLK)
        clk_dac_i   : in  std_logic;
        rst_dac_n_i : in  std_logic;

        -- dac_clk-domain data stream -> ad9744_ctrl (valid-only, no back-pressure).
        data_o        : out std_logic_vector(DATA_WIDTH-1 downto 0);  -- 48-bit signed
        data_valid_o  : out std_logic                                 -- 1-cycle pulse
    );
end entity ad9744_stream_gen;

architecture rtl of ad9744_stream_gen is

    -- ---- register-map (sys_clk) outputs ---------------------------------
    signal freq      : std_logic_vector(31 downto 0);
    signal ampl_lo   : std_logic_vector(31 downto 0);
    signal ampl_hi   : std_logic_vector(31 downto 0);
    signal dc_lo     : std_logic_vector(31 downto 0);
    signal dc_hi     : std_logic_vector(31 downto 0);
    signal rst_reg   : std_logic;
    signal freq_sel  : std_logic;                     -- FREQ_SEL.sel (sys_clk): 1 = external freq_ext_i
    signal offset_lo : std_logic_vector(31 downto 0); -- OFFSET_LO
    signal offset_hi : std_logic_vector(31 downto 0); -- OFFSET_HI

    -- ---- amplitude seed (sys_clk) : AMPL holds the CORDIC x0 seed ---------
    signal ampl_48 : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal a32     : signed(31 downto 0);
    signal x0_sys  : std_logic_vector(31 downto 0);

    -- ---- CDC (sys_clk <-> dac_clk) --------------------------------------
    signal freq_dac  : std_logic_vector(31 downto 0);
    signal x0_dac    : std_logic_vector(31 downto 0);
    signal dc_dac    : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal rst_dac   : std_logic;                       -- pulse
    signal rst_dac_high : std_logic;

    -- ---- external frequency source (sys_clk -> dac_clk) ------------------
    signal freq_sel_src     : std_logic_vector(0 downto 0);
    signal freq_sel_dac     : std_logic_vector(0 downto 0);
    signal sel_ext          : std_logic;                       -- external selected (dac_clk)
    signal freq_ext_inc     : std_logic_vector(PHASE_WIDTH-1 downto 0);   -- 48-bit code -> phase inc (sys_clk)
    signal freq_ext_inc_dac : std_logic_vector(PHASE_WIDTH-1 downto 0);   -- synced to dac_clk
    signal freq_off_reg     : unsigned(freq_ext_i'length-1 downto 0);     -- offset-applied code (sys_clk, pipe stage)
    signal offset_48        : std_logic_vector(freq_ext_i'length-1 downto 0);  -- assembled offset (sys_clk)
    signal phase_inc        : std_logic_vector(PHASE_WIDTH-1 downto 0);   -- muxed increment (dac_clk)

    -- ---- datapath (dac_clk) ----------------------------------------------
    signal phase     : unsigned(PHASE_WIDTH-1 downto 0) := (others => '0');
    signal data_valid : std_logic := '0';
    signal sample    : std_logic_vector(DATA_WIDTH-1 downto 0) := (others => '0');

    -- ---- CORDIC sine pipeline (dac_clk) ----------------------------------
    signal cord_valid_i : std_logic := '0';
    signal cord_valid_o : std_logic;
    signal cord_y       : std_logic_vector(CORDIC_WIDTH-1 downto 0);

    ---------------------------------------------------------------------------
    -- Phase-increment statistics (dac_clk).  This is the actual phase increment
    -- fed to the accumulator (`phase_inc`), i.e. the "real frequency generated":
    -- FREQ_SEL=1 -> the offset-applied + scaled external code, FREQ_SEL=0 -> the
    -- legacy FREQ value.  It is sampled every dac_clk cycle (time-weighted).  A
    -- run-length detector (shortcut) means the expensive square only runs when the
    -- value changes or at a window boundary, so no per-cycle 48x48 multiply is
    -- needed (cf. link_stats).  One fixed ~10 Hz window is published (PHASE_*) and
    -- the accumulators cross dac_clk -> sys_clk for the register map.
    ---------------------------------------------------------------------------
    constant C_PHASE_WIN : unsigned(31 downto 0) :=
        to_unsigned(DAC_CLK_FREQ_HZ / 10, 32);   -- ~10 Hz window (dac_clk cycles)

    -- live (current) window accumulators (dac_clk)
    signal ph_win_cnt : unsigned(31 downto 0)  := (others => '0');
    signal ph_sum     : unsigned(95 downto 0)  := (others => '0');
    signal ph_sumsq   : unsigned(127 downto 0) := (others => '0');
    signal ph_min     : unsigned(47 downto 0)  := (others => '1');
    signal ph_max     : unsigned(47 downto 0)  := (others => '0');

    -- run-length tracker (dac_clk): count consecutive cycles the current value is present
    signal ph_cur     : unsigned(47 downto 0)  := (others => '0');
    signal ph_run     : unsigned(31 downto 0)  := (others => '0');

    -- published (latched) window -> register map (crossed to sys_clk)
    signal l_ph_cnt   : unsigned(31 downto 0)  := (others => '0');
    signal l_ph_sum   : unsigned(95 downto 0)  := (others => '0');
    signal l_ph_sumsq : unsigned(127 downto 0) := (others => '0');
    signal l_ph_min   : unsigned(47 downto 0)  := (others => '0');
    signal l_ph_max   : unsigned(47 downto 0)  := (others => '0');

    -- sumsq commit FSM: computes run * value^2 for the just-ended run
    type t_phc_state is (PHC_IDLE, PHC_SQR, PHC_MUL_SET, PHC_MUL, PHC_PUB);
    signal phc_state   : t_phc_state := PHC_IDLE;
    signal phc_req     : std_logic   := '0';   -- run-end commit request (sticky)
    signal phc_rv      : unsigned(47 downto 0) := (others => '0');  -- run value
    signal phc_rn      : unsigned(31 downto 0) := (others => '0');  -- run length
    signal phc_rb      : std_logic   := '0';   -- 1 = this commit closes the window
    signal phc_n       : unsigned(31 downto 0) := (others => '0');
    signal phc_bound   : std_logic   := '0';
    signal phc_sq      : unsigned(95 downto 0)  := (others => '0');  -- phc_v^2
    signal phc_sq_x    : unsigned(47 downto 0)  := (others => '0');  -- squarer bit-scan
    signal phc_sq_sh   : unsigned(95 downto 0)  := (others => '0');  -- squarer multiplicand
    signal phc_sq_it   : unsigned(5 downto 0)   := (others => '0');
    signal phc_m_x     : unsigned(31 downto 0)  := (others => '0');  -- bit-scan of phc_n
    signal phc_m_sh    : unsigned(127 downto 0) := (others => '0');  -- phc_v^2 << it
    signal phc_m_acc   : unsigned(127 downto 0) := (others => '0');  -- run * phc_v^2
    signal phc_m_it    : unsigned(5 downto 0)   := (others => '0');

    -- register-map (sys_clk) + CDC (dac_clk <-> sys_clk) for the statistics
    signal phc_rst_sys  : std_logic;                     -- PHASE_RST pulse (sys_clk)
    signal phc_rst_dac  : std_logic;                     -- sys -> dac pulse
    signal ph_win_cnt_sys : std_logic_vector(31 downto 0);
    signal ph_sum_sys     : std_logic_vector(95 downto 0);
    signal ph_sumsq_sys   : std_logic_vector(127 downto 0);
    signal ph_min_sys     : std_logic_vector(47 downto 0);
    signal ph_max_sys     : std_logic_vector(47 downto 0);

    ---------------------------------------------------------------------------
    -- Frequency-code -> phase-increment scaling (2^PHASE_WIDTH = one cycle):
    --   phase_inc = freq_ext * FREQ_RF / DAC_CLK_FREQ_HZ          (48-bit inc)
    -- Implemented as ((freq_ext * c_m) >> c_shift) with c_m/2^c_shift = that
    -- ratio.  The multiplier is kept wide enough (31 bits) that c_m stays in range
    -- for a freq_rf up to ~1.6 GHz (the hard limit is the VHDL 32-bit integer used
    -- to build it); the exact target (-1.6 GHz) is reached when
    -- freq_rf just below 8 * DAC_CLK_FREQ_HZ.  c_shift = 28 gives ~2^-28 relative
    -- precision on the ratio.  Because the accumulator is PHASE_WIDTH wide this
    -- yields a PHASE_WIDTH-bit increment whose low bits are not lost -- so a small
    -- freq_ext still advances the phase (a sub-LSB frequency is represented, not
    -- truncated to 0).  The phase word is taken mod 2^PHASE_WIDTH, so a code with
    -- f >= dac_clk wraps (and f >= dac_clk/2 already mirrors, see the header).
    ---------------------------------------------------------------------------
    constant c_shift  : integer := 28;
    constant c_m      : unsigned(30 downto 0) :=
        to_unsigned(integer((real(FREQ_RF) / real(DAC_CLK_FREQ_HZ)) *
                            (2.0 ** c_shift) + 0.5), 31);
begin

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.ad9744_stream_gen_regs
        port map (
            rst_n_i              => rst_sys_n_i,
            clk_i                => clk_sys_i,
            wb_i                 => wb_i,
            wb_o                 => wb_o,

            FREQ_o               => freq,
            AMPL_LO_o            => ampl_lo,
            AMPL_HI_o            => ampl_hi,
            DC_LO_o              => dc_lo,
            DC_HI_o              => dc_hi,
            RST_rst_o            => rst_reg,
            FREQ_SEL_sel_o       => freq_sel,
            OFFSET_LO_o          => offset_lo,
            OFFSET_HI_o          => offset_hi,

            -- phase-increment statistics (last ~10 Hz window, latched)
            PHASE_RST_rst_o      => phc_rst_sys,
            PHASE_CNT_i          => ph_win_cnt_sys,
            PHASE_MIN_LO_i       => ph_min_sys(31 downto 0),
            PHASE_MIN_HI_i       => x"0000" & ph_min_sys(47 downto 32),
            PHASE_MAX_LO_i       => ph_max_sys(31 downto 0),
            PHASE_MAX_HI_i       => x"0000" & ph_max_sys(47 downto 32),
            PHASE_SUM_LO_i       => ph_sum_sys(31 downto 0),
            PHASE_SUM_MID_i      => ph_sum_sys(63 downto 32),
            PHASE_SUM_HI_i       => ph_sum_sys(95 downto 64),
            PHASE_SUMSQ_LO_i     => ph_sumsq_sys(31 downto 0),
            PHASE_SUMSQ_MID_i    => ph_sumsq_sys(63 downto 32),
            PHASE_SUMSQ_HI_i     => ph_sumsq_sys(95 downto 64),
            PHASE_SUMSQ_VHI_i    => ph_sumsq_sys(127 downto 96)
        );

    ---------------------------------------------------------------------------
    -- Assemble the 48-bit signed values and clip the amplitude seed to the
    -- signed 32-bit CORDIC window (bounds avoided: +-2^31 overflow VHDL integer).
    ---------------------------------------------------------------------------
    ampl_48 <= ampl_hi(15 downto 0) & ampl_lo;

    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                a32 <= (others => '0');
            else
                if signed(ampl_48) > to_signed(2147483647, DATA_WIDTH) then
                    a32 <= to_signed(2147483647, 32);
                elsif signed(ampl_48) < to_signed(-2147483647, DATA_WIDTH) then
                    a32 <= to_signed(-2147483647, 32);
                else
                    a32 <= signed(ampl_48(31 downto 0));
                end if;
            end if;
        end if;
    end process;

    x0_sys <= std_logic_vector(a32);

    ---------------------------------------------------------------------------
    -- Config crossing (sys_clk -> dac_clk) : level, 2-stage.
    ---------------------------------------------------------------------------
    i_freq : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_dac_i, reset_i => not rst_dac_n_i,
            data_i  => freq, data_o => freq_dac
        );

    i_x0 : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_dac_i, reset_i => not rst_dac_n_i,
            data_i  => x0_sys, data_o => x0_dac
        );

    i_dc : entity colibri.synchro
        generic map (g_DATA_LENGTH => DATA_WIDTH, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_dac_i, reset_i => not rst_dac_n_i,
            data_i  => dc_hi(15 downto 0) & dc_lo,
            data_o  => dc_dac
        );

    -- Software reset (sys_clk -> dac_clk, pulse) for the relocated datapath,
    -- useful after reconfiguring the ADF4351 / messing with the clock.
    i_rst : entity colibri.synchro_pulse
        generic map (g_NUM_STAGES => 2)
        port map (
            src_clk_i => clk_sys_i, dst_clk_i => clk_dac_i,
            pulse_i   => rst_reg, pulse_o => rst_dac
        );

    rst_dac_high <= (not rst_dac_n_i) or rst_dac;

    ---------------------------------------------------------------------------
    -- Frequency source: FREQ_SEL picks the legacy FREQ phase increment or the
    -- external 48-bit frequency code.  The code is converted to a PHASE_WIDTH-bit
    -- phase increment in sys_clk (it only changes on config), then crossed to
    -- dac_clk alongside the 1-bit select.  Both are level-crossed with the same
    -- 2-stage colibri.synchro used for FREQ, so no new clock-group/XDC entry is
    -- needed.
    --
    -- OFFSET_LO/OFFSET_HI (sys_clk) form the 48-bit unsigned frequency offset
    -- added to freq_ext_i before the scaling.  The addition is
    -- deliberately done in the code domain (mod 2^48, wrapping), so the offset is
    -- in the same linear units as the code (0 -> 0 Hz, 2^48-1 -> FREQ_RF Hz) and the
    -- legacy FREQ register path is unaffected.
    ---------------------------------------------------------------------------
    -- Assemble the 48-bit unsigned frequency offset (OFFSET_HI contributes its
    -- low 16 bits, the AMPL/DC LO/HI pattern).  The concatenation target is a
    -- std_logic_vector so the & resolves unambiguously (as for ampl_48).
    offset_48 <= offset_hi(15 downto 0) & offset_lo;

    -- Pipelined frequency scaler.  The offset addition (wrapping mod 2^48) is
    -- done in its own registered stage, then the 48x31 multiplier runs against the
    -- registered result in the next cycle, so the add and the multiply are not
    -- on the same 5 ns sys_clk critical path.  `freq_ext_i`/`offset` only change on
    -- host writes, so the extra cycle is harmless.  The legacy FREQ register path
    -- is unaffected (this result is only consumed by the mux below when
    -- FREQ_SEL.sel = 1).
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                freq_off_reg <= (others => '0');
            else
                freq_off_reg <= unsigned(freq_ext_i) + unsigned(offset_48);
            end if;
        end if;
    end process;

    process (clk_sys_i)
        variable freq_mul : unsigned(c_m'length + freq_off_reg'length - 1 downto 0);
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                freq_ext_inc <= (others => '0');
            else
                freq_mul := freq_off_reg * c_m;
                -- Keep the top (full) PHASE_WIDTH bits of the widened product: the
                -- increment now carries the low-order precision of the 48-bit code
                -- down to 2^-PHASE_WIDTH of a cycle (no truncation to 0).
                freq_ext_inc <= std_logic_vector(
                    freq_mul(c_shift + PHASE_WIDTH - 1 downto c_shift));
            end if;
        end if;
    end process;

    i_freq_ext : entity colibri.synchro
        generic map (g_DATA_LENGTH => PHASE_WIDTH, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_dac_i, reset_i => not rst_dac_n_i,
            data_i  => freq_ext_inc, data_o => freq_ext_inc_dac
        );

    freq_sel_src(0) <= freq_sel;
    i_freq_sel : entity colibri.synchro
        generic map (g_DATA_LENGTH => 1, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_dac_i, reset_i => not rst_dac_n_i,
            data_i  => freq_sel_src, data_o => freq_sel_dac
        );
    sel_ext <= freq_sel_dac(0);

    -- Selected phase increment for the stream generator (both operands are in
    -- dac_clk; the mux is therefore in the dac_clk domain).  The external code
    -- gives a full PHASE_WIDTH-bit increment (fine frequency tuning).  The legacy
    -- FREQ register is a 32-bit increment addressed against a 2^32 accumulator, so
    -- to keep its meaning unchanged in the PHASE_WIDTH-wide accumulator it is
    -- shifted up into the high bits: the LSB still corresponds to one 2^32 part of
    -- a cycle (freq = FREQ_register * dac_clk / 2^32, as before).
    phase_inc <= freq_ext_inc_dac when sel_ext = '1'
                 else (std_logic_vector(freq_dac) &
                       std_logic_vector(to_unsigned(0, PHASE_WIDTH - freq_dac'length)));

    ---------------------------------------------------------------------------
    -- CORDIC sine core: ROTATE/CIRCULAR, mag/phase -> sin/cos.  x0 = amplitude/K
    -- seed, y0 = 0, z = phase -> y_o = AMPL*sin(phase).  Fully pipelined.  z is
    -- the top CORDIC_WIDTH bits of the PHASE_WIDTH accumulator (phase-truncation):
    -- the accumulator keeps the low fractional bits for fine frequency tuning while
    -- the CORDIC still sees one full cycle in its native 2^CORDIC_WIDTH word.
    ---------------------------------------------------------------------------
    i_cordic : entity work.gc_cordic_top
        generic map (
            g_WIDTH      => CORDIC_WIDTH,
            g_ITERATIONS => CORDIC_ITERS
        )
        port map (
            clk_i     => clk_dac_i,
            rst_i     => rst_dac_high,
            mode_i    => "1",          -- c_MODE_ROTATE
            submode_i => "00",         -- c_SUBMODE_CIRCULAR
            x_i       => x0_dac,
            y_i       => (others => '0'),
            z_i       => std_logic_vector(
                             phase(PHASE_WIDTH-1 downto PHASE_WIDTH - CORDIC_WIDTH)),
            valid_i   => cord_valid_i,
            x_o       => open,
            y_o       => cord_y,
            z_o       => open,
            valid_o   => cord_valid_o,
            lim_x_o   => open,
            lim_y_o   => open,
            mode_o    => open,
            submode_o => open
        );

    ---------------------------------------------------------------------------
    -- Free-running emission (dac_clk) : the generator always streams a sine.
    -- The CORDIC is fed on every cycle (the phase advances once per fed sample)
    -- and its completed results are emitted as they validate, so the pipeline
    -- stays full and the rate is dac_clk (~210 MSPS), not the g_ITERATIONS+1
    -- latency.  The sink always consumes (valid-only, no back-pressure), so a
    -- sample is never dropped.  DC is added as the sine's DC offset; FREQ = 0
    -- therefore yields a constant DC level.
    ---------------------------------------------------------------------------
    process (clk_dac_i)
    begin
        if rising_edge(clk_dac_i) then
            if rst_dac_high = '1' then
                phase         <= (others => '0');
                data_valid    <= '0';
                sample        <= (others => '0');
                cord_valid_i  <= '0';
            else
                data_valid   <= '0';
                cord_valid_i <= '1';
                phase        <= phase + unsigned(phase_inc);

                -- Emit each completed CORDIC result as it validates (continuous
                -- once the pipeline is full).
                if cord_valid_o = '1' then
                    sample      <= std_logic_vector(
                                       resize(signed(cord_y) + signed(dc_dac), DATA_WIDTH));
                    data_valid  <= '1';
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Phase-increment statistics engine (dac_clk).  A run-length tracker counts
    -- consecutive cycles of the same `phase_inc`; each run-end (value change or a
    -- window boundary) asks the commit FSM to add run * value^2 to the sum-of-squares
    -- accumulator (computed with a multi-cycle shift-add -- no per-cycle 48x48
    -- multiply, cf. link_stats).  Count / sum / min / max are accumulated every cycle
    -- (cheap).  The window is C_PHASE_WIN cycles; at the boundary the last run is
    -- committed and the window published (PHASE_*), then restarted.
    --
    -- Known limitations (all negligible for the intended use -- phase_inc only
    -- changes on host/UART-bound writes, >~10^5 dac_clk cycles apart, and the window
    -- is ~2*10^7 cycles, so the ~83-cycle commit FSM is essentially always idle):
    --   * A run-end that lands while the FSM is still committing a previous run would
    --     overwrite the single-deep commit request (phc_rv/phc_rn/phc_rb) and drop that
    --     run's sum-of-squares / boundary-flag; this needs two run-ends within ~83
    --     cycles (impossible via host config).
    --   * If the value changes exactly on a window-boundary cycle, that one sample is
    --     counted in count/sum/min/max but not in sum-of-squares (~1 sample in 2*10^7).
    --   * l_ph_sumsq is published by the FSM ~83 cycles after the count/sum/min/max
    --     latch, so for ~0.4 us per 100 ms a reader could see the previous window's
    --     sum-of-squares with the current count/sum/min/max.
    ---------------------------------------------------------------------------
    process (clk_dac_i)
        variable vv     : unsigned(47 downto 0);
        variable vcnt   : unsigned(31 downto 0);
        variable vsum   : unsigned(95 downto 0);
        variable vmin   : unsigned(47 downto 0);
        variable vmax   : unsigned(47 downto 0);
        variable vrun   : unsigned(31 downto 0);
        variable vcur   : unsigned(47 downto 0);
    begin
        if rising_edge(clk_dac_i) then
            -- The software reset (PHASE_RST, crossed to dac_clk) clears the
            -- statistics without touching the waveform datapath.
            if rst_dac_high = '1' or phc_rst_dac = '1' then
                ph_win_cnt <= (others => '0');
                ph_sum     <= (others => '0');
                ph_sumsq   <= (others => '0');
                ph_min     <= (others => '1');
                ph_max     <= (others => '0');
                ph_cur     <= (others => '0');
                ph_run     <= (others => '0');
                l_ph_cnt   <= (others => '0');
                l_ph_sum   <= (others => '0');
                l_ph_sumsq <= (others => '0');
                l_ph_min   <= (others => '0');
                l_ph_max   <= (others => '0');
                phc_state  <= PHC_IDLE;
                phc_req    <= '0';
                phc_rv     <= (others => '0');
                phc_rn     <= (others => '0');
                phc_rb     <= '0';
                phc_n      <= (others => '0');
                phc_bound  <= '0';
                phc_sq     <= (others => '0');
                phc_sq_x   <= (others => '0');
                phc_sq_sh  <= (others => '0');
                phc_sq_it  <= (others => '0');
                phc_m_x    <= (others => '0');
                phc_m_sh   <= (others => '0');
                phc_m_acc  <= (others => '0');
                phc_m_it   <= (others => '0');
            else
                -- ---- run-length tracker ------------------------------------
                vv   := unsigned(phase_inc);
                vcnt := ph_win_cnt + 1;
                vsum := ph_sum + resize(vv, ph_sum'length);
                vmin := ph_min;
                vmax := ph_max;
                vrun := ph_run;
                vcur := ph_cur;

                if vv < vmin then vmin := vv; end if;
                if vv > vmax then vmax := vv; end if;

                if vcnt = C_PHASE_WIN then
                    -- Close this window: publish count/sum/min/max now (the sum of
                    -- squares is published when the final-run commit completes),
                    -- request the final-run commit, and restart the window.  The
                    -- C_PHASE_WIN-th sample (vv) is part of the closing window; if it
                    -- shares the current run's value it is folded into that run.
                    l_ph_cnt <= vcnt;
                    l_ph_sum <= vsum;
                    l_ph_min <= vmin;
                    l_ph_max <= vmax;
                    phc_req  <= '1';
                    if vv = vcur then
                        phc_rv <= vcur;
                        phc_rn <= vrun + 1;     -- include this cycle's sample
                    else
                        phc_rv <= vcur;         -- the ended run (up to the previous cycle)
                        phc_rn <= vrun;
                    end if;
                    phc_rb   <= '1';
                    vcnt := (others => '0');
                    vsum := (others => '0');
                    vmin := (others => '1');
                    vmax := (others => '0');
                    vrun := (others => '0');
                    vcur := vv;
                else
                    -- End-of-run on a value change (request its commit), else count on.
                    if vv /= vcur then
                        phc_req <= '1';
                        phc_rv  <= vcur;
                        phc_rn  <= vrun;
                        phc_rb  <= '0';
                        vcur := vv;
                        vrun := (others => '1');
                    else
                        vrun := vrun + 1;
                    end if;
                end if;

                ph_win_cnt <= vcnt;
                ph_sum     <= vsum;
                ph_min     <= vmin;
                ph_max     <= vmax;
                ph_run     <= vrun;
                ph_cur     <= vcur;

                -- ---- sum-of-squares commit FSM (multi-cycle, run-end only) ----
                case phc_state is
                when PHC_IDLE =>
                    if phc_req = '1' then
                        phc_n       <= phc_rn;
                        phc_bound   <= phc_rb;
                        phc_sq      <= (others => '0');
                        phc_sq_x    <= phc_rv;
                        phc_sq_sh   <= resize(phc_rv, 96);
                        phc_sq_it   <= (others => '0');
                        phc_m_acc   <= (others => '0');
                        phc_m_it    <= (others => '0');
                        phc_req     <= '0';
                        phc_state   <= PHC_SQR;
                    end if;
                when PHC_SQR =>
                    -- shift-and-add squarer: phc_sq = phc_v^2 (over 48 bits)
                    if phc_sq_x(0) = '1' then
                        phc_sq <= phc_sq + phc_sq_sh;
                    end if;
                    phc_sq_x  <= '0' & phc_sq_x(47 downto 1);
                    phc_sq_sh <= phc_sq_sh(94 downto 0) & '0';
                    if phc_sq_it = 47 then
                        phc_sq_it <= (others => '0');
                        phc_state <= PHC_MUL_SET;
                    else
                        phc_sq_it <= phc_sq_it + 1;
                    end if;
                when PHC_MUL_SET =>
                    -- phc_sq now holds phc_v^2; set up the multiplier over phc_n.
                    phc_m_x   <= phc_n;
                    phc_m_sh  <= resize(phc_sq, 128);
                    phc_m_acc <= (others => '0');
                    phc_m_it  <= (others => '0');
                    phc_state <= PHC_MUL;
                when PHC_MUL =>
                    -- shift-and-add multiply: phc_m_acc = phc_n * phc_v^2 (32 bits)
                    if phc_m_x(0) = '1' then
                        phc_m_acc <= phc_m_acc + phc_m_sh;
                    end if;
                    phc_m_x  <= '0' & phc_m_x(31 downto 1);
                    phc_m_sh <= phc_m_sh(126 downto 0) & '0';
                    if phc_m_it = 31 then
                        phc_m_it <= (others => '0');
                        phc_state <= PHC_PUB;
                    else
                        phc_m_it <= phc_m_it + 1;
                    end if;
                when PHC_PUB =>
                    if phc_bound = '1' then
                        l_ph_sumsq <= ph_sumsq + resize(phc_m_acc, 128);
                        ph_sumsq   <= (others => '0');
                    else
                        ph_sumsq <= ph_sumsq + resize(phc_m_acc, 128);
                    end if;
                    phc_state <= PHC_IDLE;
                end case;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Statistics CDC : PHASE_RST (sys_clk pulse) -> dac_clk; the published window
    -- (count/sum/sum-of-squares/min/max) crosses dac_clk -> sys_clk.  These only
    -- change once per ~10 Hz window boundary, so the multi-bit crossing is free of a
    -- mid-word race in practice (cf. ad9744_ctrl).
    ---------------------------------------------------------------------------
    i_ph_rst_cc : entity colibri.synchro_pulse
        generic map (g_NUM_STAGES => 2)
        port map (
            src_clk_i => clk_sys_i, dst_clk_i => clk_dac_i,
            pulse_i   => phc_rst_sys, pulse_o => phc_rst_dac
        );

    i_ph_cnt_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_ph_cnt), data_o => ph_win_cnt_sys
        );

    i_ph_sum_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 96, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_ph_sum), data_o => ph_sum_sys
        );

    i_ph_sumsq_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 128, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_ph_sumsq), data_o => ph_sumsq_sys
        );

    i_ph_min_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 48, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_ph_min), data_o => ph_min_sys
        );

    i_ph_max_sync : entity colibri.synchro
        generic map (g_DATA_LENGTH => 48, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => std_logic_vector(l_ph_max), data_o => ph_max_sys
        );

    data_o       <= sample;
    data_valid_o <= data_valid;

end architecture rtl;
