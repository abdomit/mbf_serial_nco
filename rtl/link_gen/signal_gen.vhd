--------------------------------------------------------------------------------
-- signal_gen : TX signal generator (self-contained, replaces the host-payload path).
--
-- This is the frame SOURCE for `uart_frame_tx_wrapper`.  It owns its Cheby Wishbone
-- register slave (`link_gen_regs`, sys_clk) for mode / frequency / amplitude /
-- level, the sys_clk -> clk_tx config crossing (colibri CDC primitives), and the
-- clk_tx waveform datapath.  It drives `uart_frame_tx_wrapper.data_i` /
-- `data_valid_i`; the always-on wrapper reports ready (`tx_ready_o` = 1), so the
-- source is never back-pressured and the line carries a continuous waveform.
--
-- Modes (CTRL.mode):
--   0 = MANUAL : send `DATA` once per `TRIG` pulse (an arbitrary single value).
--   1 = DC     : send `DC` on every frame while `CTRL.en` is set.
--   2 = SINE   : send `AMPL * sin(phase)` on every frame while `CTRL.en` is set;
--                the 32-bit phase accumulator advances by `FREQ` each time the CORDIC
--                is fed.  The host FREQ = f_sine*2^32/frame_rate mapping assumes one
--                feed per frame (true only while the source is back-pressured); the
--                always-on wrapper reports ready, so the phase advances at the CORDIC
--                feed rate and the on-wire tone is scaled accordingly (not WYSIWYG).
--
-- The payload is a 48-bit signed value (bit 47 = sign), matching how `link_stats`
-- interprets the received data plane.  clk_tx is already an asynchronous clock
-- group, so no new set_clock_groups / XDC entry is required (the config crossing
-- uses only the existing colibri.synchro level pattern used by the other CDC crossings).
--
-- Sine reconstruction (CORDIC):
--   The sine is computed with the pipelined general-cores `gc_cordic_top` in
--   ROTATE/CIRCULAR mode (mag/phase -> sin/cos, no ROM table).  With x0=amplitude
--   and y0=0 it yields  yn = K * x0 * sin(phase), where K ~= 1.6467 is the
--   intrinsic CORDIC gain.  To make the output equal AMPL_desired*sin(phase) the
--   HOST writes the CORDIC x0 seed (AMPL_desired / K) into AMPL, so the seed is
--   already gain-corrected and there is NO multiply on the sys_clk or clk_tx
--   datapath (a hardware /K multiply is removed because it did not close timing).
--   The 32-bit seed is clipped to the CORDIC range in sys_clk and crossed to clk_tx.
--   Because the amplitude is folded into x0 up front, there is NO amplitude*sin
--   multiply on the clk_tx datapath (the path that used to break timing) - the
--   CORDIC is purely shift-and-add.
--
--   Angle format (gc_cordic_top, FULL_SCALE_180): -FS..FS maps to -180..+180 deg
--   with FS=2^(g_WIDTH-1)-1, so a full 360-deg cycle is 2^g_WIDTH.  The 32-bit
--   phase accumulator wraps at 2^32, so the g_WIDTH=32 phase value can be fed to
--   the CORDIC directly as its angle (the signed reinterpretation of an unsigned
--   wrap is exactly a mod-360 angle).  g_WIDTH=32 also keeps the datapath adds thin
--   enough to close at 250 MHz (more margin at ~176 MHz), while g_ITERATIONS=24 gives ~24-bit sin accuracy.
--   The CORDIC is fed only when a sine sample is requested (frames are far apart),
--   so the g_ITERATIONS+1 pipeline latency is hidden between emissions.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

library colibri;

entity signal_gen is
    generic (
        DATA_WIDTH   : integer := 48;
        PHASE_WIDTH  : integer := 32;
        CORDIC_WIDTH : integer := 32;      -- gc_cordic_top data width (amplitude seed)
        CORDIC_ITERS : integer := 24       -- CORDIC pipeline stages
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- Waveform datapath domain (clk_tx, ~176.19 MHz)
        clk_tx_i     : in  std_logic;
        rst_tx_n_i   : in  std_logic;

        -- clk_tx-domain frame source to uart_frame_tx.
        data_o        : out std_logic_vector(DATA_WIDTH-1 downto 0);  -- 48-bit signed
        data_valid_o  : out std_logic;                                -- 1-cycle pulse
        tx_ready_i    : in  std_logic                                 -- always 1 (always-on TX wrapper)
    );
end entity signal_gen;

architecture rtl of signal_gen is
    -- Mode encoding (CTRL.mode).
    constant MODE_MANUAL : std_logic_vector(1 downto 0) := "00";
    constant MODE_DC     : std_logic_vector(1 downto 0) := "01";
    constant MODE_SINE   : std_logic_vector(1 downto 0) := "10";

    -- ---- register-map (sys_clk) outputs ---------------------------------
    signal ctrl_en    : std_logic;
    signal ctrl_mode  : std_logic_vector(1 downto 0);
    signal freq       : std_logic_vector(31 downto 0);
    signal ampl_lo    : std_logic_vector(31 downto 0);
    signal ampl_hi    : std_logic_vector(31 downto 0);
    signal dc_lo      : std_logic_vector(31 downto 0);
    signal dc_hi      : std_logic_vector(31 downto 0);
    signal data_lo    : std_logic_vector(31 downto 0);
    signal data_hi    : std_logic_vector(31 downto 0);
    signal trig       : std_logic;

    -- ---- amplitude seed (sys_clk) : AMPL already holds the CORDIC x0 seed
    --      (amplitude / K, host-converted; K ~= 1.6467 is the CORDIC gain). ----
    signal ampl_48   : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal a32       : signed(31 downto 0);
    signal x0_sys    : std_logic_vector(31 downto 0);

    -- ---- CDC (sys_clk <-> clk_tx) ----------------------------------------
    signal ctrl_src  : std_logic_vector(2 downto 0);
    signal ctrl_a    : std_logic_vector(2 downto 0);
    signal freq_tx    : std_logic_vector(31 downto 0);
    signal x0_a      : std_logic_vector(31 downto 0);   -- amplitude/K seed
    signal dc_a      : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal data_a    : std_logic_vector(DATA_WIDTH-1 downto 0);
    signal trig_a    : std_logic;                       -- pulse

    signal en_a   : std_logic;
    signal mode_a : std_logic_vector(1 downto 0);

    signal st_src_vec    : std_logic_vector(0 downto 0); -- clk_tx -> sys (level)
    signal st_sync_vec   : std_logic_vector(0 downto 0);
    signal streaming_sys : std_logic;

    -- ---- waveform datapath (clk_tx) --------------------------------------
    signal phase      : unsigned(PHASE_WIDTH-1 downto 0) := (others => '0');
    signal trig_armed : std_logic := '0';
    signal data_valid : std_logic := '0';
    signal sample     : std_logic_vector(DATA_WIDTH-1 downto 0) := (others => '0');
    signal streaming  : std_logic := '0';

    -- ---- CORDIC sine pipeline (clk_tx) -----------------------------------
    signal cord_valid_i : std_logic := '0';
    signal cord_valid_o : std_logic;
    signal cord_y       : std_logic_vector(CORDIC_WIDTH-1 downto 0);
    signal cord_pending : std_logic := '0';                -- a sine sample in flight
    signal sine_sample  : std_logic_vector(DATA_WIDTH-1 downto 0) := (others => '0');
    signal sine_sample_r: std_logic := '0';                -- cordic output just latched
begin

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.link_gen_regs
        port map (
            rst_n_i              => rst_sys_n_i,
            clk_i                => clk_sys_i,
            wb_i                 => wb_i,
            wb_o                 => wb_o,

            CTRL_en_o            => ctrl_en,
            CTRL_mode_o          => ctrl_mode,
            FREQ_o               => freq,
            AMPL_LO_o            => ampl_lo,
            AMPL_HI_o            => ampl_hi,
            DC_LO_o              => dc_lo,
            DC_HI_o              => dc_hi,
            DATA_LO_o            => data_lo,
            DATA_HI_o            => data_hi,
            TRIG_trig_o          => trig,
            STATUS_streaming_i   => streaming_sys
        );

    ---------------------------------------------------------------------------
    -- Amplitude seed in sys_clk: the host writes the CORDIC x0 seed (= amplitude
    -- divided by the CORDIC gain K) into AMPL, so the CORDIC output is exactly
    -- AMPL_desired*sin(phase) with NO gain multiply on the datapath.  We only
    -- clip the 48-bit seed to the signed 32-bit CORDIC window here.
    ---------------------------------------------------------------------------
    ampl_48 <= ampl_hi(15 downto 0) & ampl_lo;

    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                a32 <= (others => '0');
            else
                -- Clip the 48-bit seed to the signed 32-bit CORDIC window.
                -- (Bounds are +-(2**31 - 1); the extreme +-2**31 literals are
                -- avoided because 2**31 overflows the VHDL integer type.  Clipping
                -- the exact -2**31 to -2**31+1 is a 1-LSB difference, immaterial.)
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
    -- Config crossing (sys_clk -> clk_tx) : level, 2-stage.
    ---------------------------------------------------------------------------
    ctrl_src(2) <= ctrl_en;
    ctrl_src(1 downto 0) <= ctrl_mode;
    i_ctrl : entity colibri.synchro
        generic map (g_DATA_LENGTH => 3, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_tx_i, reset_i => not rst_tx_n_i,
            data_i  => ctrl_src, data_o => ctrl_a
        );
    en_a   <= ctrl_a(2);
    mode_a <= ctrl_a(1 downto 0);

    i_freq : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_tx_i, reset_i => not rst_tx_n_i,
            data_i  => freq, data_o => freq_tx
        );

    i_x0 : entity colibri.synchro
        generic map (g_DATA_LENGTH => 32, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_tx_i, reset_i => not rst_tx_n_i,
            data_i  => x0_sys, data_o => x0_a
        );

    i_dc : entity colibri.synchro
        generic map (g_DATA_LENGTH => DATA_WIDTH, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_tx_i, reset_i => not rst_tx_n_i,
            data_i  => dc_hi(15 downto 0) & dc_lo,
            data_o  => dc_a
        );

    i_data : entity colibri.synchro
        generic map (g_DATA_LENGTH => DATA_WIDTH, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_tx_i, reset_i => not rst_tx_n_i,
            data_i  => data_hi(15 downto 0) & data_lo,
            data_o  => data_a
        );

    -- Manual trigger (sys_clk -> clk_tx, pulse).
    i_trig : entity colibri.synchro_pulse
        generic map (g_NUM_STAGES => 2)
        port map (
            src_clk_i => clk_sys_i, dst_clk_i => clk_tx_i,
            pulse_i   => trig, pulse_o => trig_a
        );

    ---------------------------------------------------------------------------
    -- Status back into sys_clk : streaming (clk_tx) -> sys_clk, level, 2-stage.
    ---------------------------------------------------------------------------
    st_src_vec(0) <= streaming;
    i_stream : entity colibri.synchro
        generic map (g_DATA_LENGTH => 1, g_NUM_STAGES => 2)
        port map (
            clk_i   => clk_sys_i, reset_i => not rst_sys_n_i,
            data_i  => st_src_vec, data_o => st_sync_vec
        );
    streaming_sys <= st_sync_vec(0);

    ---------------------------------------------------------------------------
    -- CORDIC sine core: ROTATE/CIRCULAR, mag/phase -> sin/cos.
    -- x_i = amplitude/K seed, y_i = 0, z_i = phase -> y_o = AMPL*sin(phase).
    -- Fully pipelined; the g_ITERATIONS+1 latency is absorbed because sine samples
    -- are requested only on frame boundaries (far apart in time).
    ---------------------------------------------------------------------------
    i_cordic : entity work.gc_cordic_top
        generic map (
            g_WIDTH      => CORDIC_WIDTH,
            g_ITERATIONS => CORDIC_ITERS
        )
        port map (
            clk_i     => clk_tx_i,
            rst_i     => not rst_tx_n_i,
            mode_i    => "1",          -- c_MODE_ROTATE
            submode_i => "00",         -- c_SUBMODE_CIRCULAR
            x_i       => x0_a,
            y_i       => (others => '0'),
            z_i       => std_logic_vector(phase),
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
    -- Emission FSM (clk_tx) : present one sample per frame, back-pressured on the
    -- transmitter.
    --  * MANUAL : one-shot `DATA` (immediate emission on trig_armed).
    --  * DC     : `DC` on every frame (immediate emission while enabled).
    --  * SINE   : feed the CORDIC once (advancing the phase), then emit its
    --             registered output when it validates.  Only one sample may be in
    --             flight (cord_pending), which also prevents phase over-advance.
    ---------------------------------------------------------------------------
    process (clk_tx_i)
    begin
        if rising_edge(clk_tx_i) then
            if rst_tx_n_i = '0' then
                phase         <= (others => '0');
                trig_armed    <= '0';
                data_valid    <= '0';
                sample        <= (others => '0');
                streaming     <= '0';
                cord_valid_i  <= '0';
                cord_pending  <= '0';
                sine_sample   <= (others => '0');
                sine_sample_r <= '0';
            else
                -- Default: no emission, no CORDIC feed this cycle.
                data_valid   <= '0';
                cord_valid_i <= '0';
                streaming    <= '0';

                -- Latch a manual trigger so a send while the TX is busy is not lost.
                if mode_a = MODE_MANUAL and trig_a = '1' then
                    trig_armed <= '1';
                elsif mode_a /= MODE_MANUAL then
                    trig_armed <= '0';
                end if;

                case mode_a is
                    when MODE_MANUAL =>
                        sample <= data_a;
                        if trig_armed = '1' and tx_ready_i = '1' then
                            data_valid <= '1';
                            trig_armed <= '0';
                        end if;

                    when MODE_DC =>
                        sample <= dc_a;
                        if en_a = '1' and tx_ready_i = '1' then
                            data_valid <= '1';
                        end if;
                        streaming <= en_a;

                    when MODE_SINE =>
                        -- Request a sine sample when the TX is idle and none in flight.
                        if en_a = '1' and tx_ready_i = '1' and cord_pending = '0' then
                            cord_valid_i <= '1';
                            phase        <= phase + unsigned(freq_tx);
                            cord_pending <= '1';
                        end if;

                        -- Capture the CORDIC result one cycle after it validates, so
                        -- the emitted sample is correct and data_valid aligns with it.
                        -- The DC field adds a signed offset to the sine (the output is
                        -- AMPL*sin(phase) + DC).  A plain 48-bit add (no saturation) is
                        -- fine: amplitude is clamped to +-2^31 and the offset is a
                        -- host-controlled value, so the sum stays within 48-bit range.
                        if sine_sample_r = '1' then
                            sample      <= std_logic_vector(
                                                resize(signed(sine_sample) + signed(dc_a),
                                                       DATA_WIDTH));
                            data_valid  <= '1';
                            cord_pending <= '0';
                        end if;
                        if cord_valid_o = '1' then
                            sine_sample   <= std_logic_vector(resize(signed(cord_y), DATA_WIDTH));
                            sine_sample_r <= '1';
                        else
                            sine_sample_r <= '0';
                        end if;

                        streaming <= en_a;

                    when others =>
                        sample <= (others => '0');
                end case;
            end if;
        end if;
    end process;

    -- Registered output: data_o is stable for the whole data_valid cycle.
    data_o       <= sample;
    data_valid_o <= data_valid;

end architecture rtl;
