--------------------------------------------------------------------------------
-- board_ctrl : on-board control (fan PWM + user LEDs).
--
-- A self-contained sys_clk module that owns the Cheby Wishbone slave
-- (`board_ctrl_regs`) and drives two on-board items:
--   * the cooling-fan PWM (KC705 J61, SM_FAN_PWM = FPGA pin L26): a free-running
--     ~24.4 kHz pulse with an 8-bit duty cycle controlled by `FAN_PWM.duty`
--     (0..255, reset 0x80 = 50%).  A 13-bit counter makes the period 8192
--     sys_clk cycles (= ~24.4 kHz at 200 MHz); the pulse is high while the
--     counter is below `duty * 32`.
--   * the two user LEDs: led(0) = ~1 Hz heartbeat, led(1) toggles once per
--     received frame (`activity_i`, a 1-cycle sys_clk pulse from the RX CDC).
--   * the measured `clk_tx` / `clk_rx` frequencies, exposed as read-only
--     CLK_TX_FREQ / CLK_RX_FREQ registers (see below).
--
-- The fan PWM and the LEDs are slow sys_clk peripherals that need no clock-domain
-- crossing, so no new set_clock_groups / XDC entry is required beyond the fan pin
-- I/O standard.  The frequency measurement additionally samples the two async
-- ~176.19 MHz clocks (clk_tx_i / clk_rx_i) against sys_clk: `frequency_measure`
-- wraps `colibri.frequency_counter`, which performs any synchronisation internally,
-- so this is still a self-contained sys_clk block with no new timing constraint.
-- The fan tach pin (U22) is not read.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

entity board_ctrl is
    generic (
        HEARTBEAT_LIMIT : integer := 99_999_999   -- ~1 Hz at 200 MHz
    );
    port (
        -- Register interface (sys_clk / UART host domain)
        clk_sys_i   : in  std_logic;
        rst_sys_n_i : in  std_logic;
        wb_i        : in  t_wishbone_slave_in;
        wb_o        : out t_wishbone_slave_out;

        -- Board input (sys_clk)
        activity_i  : in  std_logic;   -- 1-cycle pulse: a frame was received

        -- Clocks under measurement (async, ~176.19 MHz): sampled against sys_clk
        -- by `frequency_measure` and reported as CLK_TX_FREQ / CLK_RX_FREQ.
        clk_tx_i    : in  std_logic;
        clk_rx_i    : in  std_logic;

        -- Board outputs (sys_clk)
        fan_pwm_o   : out std_logic;                       -- ~24.4 kHz pulse to the cooling fan
        led_o       : out std_logic_vector(1 downto 0)     -- led(0)=heartbeat, led(1)=frame activity
    );
end entity board_ctrl;

architecture rtl of board_ctrl is

    -- ---- register-map (sys_clk) outputs ---------------------------------
    signal fan_duty  : std_logic_vector(7 downto 0);

    -- ---- measured clock frequencies (sys_clk, from frequency_measure) ----
    signal freq_tx_s : std_logic_vector(31 downto 0);
    signal freq_rx_s : std_logic_vector(31 downto 0);

    -- ---- fan PWM (sys_clk) ----------------------------------------------
    signal counter   : unsigned(12 downto 0) := (others => '0');   -- 8192 cycles period
    signal threshold : unsigned(12 downto 0);

    -- ---- LED driver (sys_clk) -------------------------------------------
    -- The heartbeat bit is HEARTBEAT_LIMIT sys_clk cycles (a generic, so the
    -- period tracks the part/clock; the counter is an unsigned wide enough for
    -- the default 99_999_999 < 2^27).
    signal heartbeat_cnt : unsigned(26 downto 0) := (others => '0');
    signal heartbeat     : std_logic := '0';
    signal led_act       : std_logic := '0';
begin

    ---------------------------------------------------------------------------
    -- Cheby-generated register map (Wishbone slave, sys_clk, relative offsets).
    ---------------------------------------------------------------------------
    i_regs : entity work.board_ctrl_regs
        port map (
            rst_n_i         => rst_sys_n_i,
            clk_i           => clk_sys_i,
            wb_i            => wb_i,
            wb_o            => wb_o,

            FAN_PWM_duty_o  => fan_duty,
            CLK_TX_FREQ_i   => freq_tx_s,
            CLK_RX_FREQ_i   => freq_rx_s
        );

    ---------------------------------------------------------------------------
    -- Frequency measurement (clk_tx / clk_rx vs sys_clk): wraps the Colibri
    -- `frequency_counter` into scalar buses so the map only sees std_logic_vector.
    ---------------------------------------------------------------------------
    i_freq_meas : entity work.frequency_measure
        generic map (
            CLK_REF_FREQ_HZ => 200_000_000,
            SAMPLE_FREQ_HZ  => 16
        )
        port map (
            clk_ref_i  => clk_sys_i,
            reset_i    => not rst_sys_n_i,
            clk_tx_i   => clk_tx_i,
            clk_rx_i   => clk_rx_i,
            freq_tx_o  => freq_tx_s,
            freq_rx_o  => freq_rx_s,
            valid_tx_o => open,
            valid_rx_o => open
        );

    ---------------------------------------------------------------------------
    -- Fan PWM : free-running 13-bit counter; threshold = duty * 32 (so an 8-bit
    -- duty 0..255 maps onto the 0..8191 period, and 0x80 = 4096 = exactly 50%).
    ---------------------------------------------------------------------------
    threshold <= resize(unsigned(fan_duty) * 32, threshold'length);   -- duty * 32, bounded to 13 bits

    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                counter <= (others => '0');
            else
                if counter = 8191 then
                    counter <= (others => '0');
                else
                    counter <= counter + 1;
                end if;
            end if;
        end if;
    end process;

    fan_pwm_o <= '1' when counter < threshold else '0';

    ---------------------------------------------------------------------------
    -- led(0) : ~1 Hz heartbeat
    ---------------------------------------------------------------------------
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                heartbeat_cnt <= (others => '0');
                heartbeat     <= '0';
            else
                if heartbeat_cnt = to_unsigned(HEARTBEAT_LIMIT, 27) then
                    heartbeat_cnt <= (others => '0');
                    heartbeat     <= not heartbeat;
                else
                    heartbeat_cnt <= heartbeat_cnt + 1;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- led(1) : toggle on every received frame
    ---------------------------------------------------------------------------
    process (clk_sys_i)
    begin
        if rising_edge(clk_sys_i) then
            if rst_sys_n_i = '0' then
                led_act <= '0';
            elsif activity_i = '1' then
                led_act <= not led_act;
            end if;
        end if;
    end process;

    led_o(0) <= heartbeat;
    led_o(1) <= led_act;

end architecture rtl;
