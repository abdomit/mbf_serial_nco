-------------------------------------------------------------------------------
-- clocking : KC705 dual-oscillator clock generation for mbf_serial_nco.
--
-- Two *uncorrelated* ~176.19 MHz clocks are produced from the two on-board
-- oscillators on the KC705:
--
--   U6  SiT9102 200 MHz fixed   -> sys_clk (BUFG)  -> MMCM A -> clk_tx (~176.19 MHz)
--   U45 Si570  156.25 MHz (def) -> IBUFDS          -> MMCM B -> clk_rx (~176.19 MHz)
--
-- Because clk_tx and clk_rx come from physically different oscillators, the two
-- domains are truly asynchronous (uncorrelated) - exactly what the
-- single-wire link is meant to exercise.
--
-- MMCM settings (VCO kept in the 600-1440 MHz range).  The exact target
-- 176.187 MHz is not reachable from the fixed source oscillators, so these are
-- the closest standard-ratio settings (both within ~20 ppm):
--   A: 200 MHz * 37 / 6 = 1233.3 MHz VCO -> (CLKOUT0/7) = 176.190476 MHz (+19.7 ppm)
--   B: 156.25 MHz * 54.125 / 8 = 1057.1 MHz VCO -> (CLKOUT0/6) = 176.188151 MHz (+6.5 ppm)
--
-- Uses only unisim primitives (IBUFDS / BUFG / MMCME2_BASE); no Xilinx IP.
-------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

library unisim;
use unisim.vcomponents.all;

entity clocking is
    generic (
        G_CLKIN_PERIOD_TX : real := 5.000;    -- ns (200 MHz)
        G_MULT_TX         : real := 37.0;     -- 200 * 37 / 6 = 1233.3 MHz VCO
        G_DIV_TX          : integer := 6;
        G_OUT0_DIV_TX     : integer := 7;     -- 1233.3 / 7 = 176.190476 MHz

        G_CLKIN_PERIOD_RX : real := 6.400;    -- ns (156.25 MHz)
        G_MULT_RX         : real := 54.125;   -- 156.25 * 54.125 / 8 = 1057.1 MHz VCO
        G_DIV_RX          : integer := 8;
        G_OUT0_DIV_RX     : integer := 6      -- 1057.1 / 6 = 176.188151 MHz
    );
    port (
        clk_p       : in  std_logic;        -- 200 MHz diff (AD12/AD11)
        clk_n       : in  std_logic;
        user_clk_p  : in  std_logic;        -- 156.25 MHz diff (K28/K29)
        user_clk_n  : in  std_logic;

        sys_clk     : out std_logic;        -- 200 MHz global (UART / host domain)
        clk_tx       : out std_logic;        -- ~176.19 MHz (TX domain, from U6)
        clk_rx       : out std_logic;        -- ~176.19 MHz (RX domain, from U45)
        locked_tx    : out std_logic;
        locked_rx    : out std_logic
    );
end entity clocking;

architecture rtl of clocking is
    signal clk_raw_sys  : std_logic;               -- IBUFDS output, 200 MHz
    signal sys_clk_int  : std_logic;               -- BUFG output, 200 MHz
    signal clk_raw_user : std_logic;               -- IBUFDS output, 156.25 MHz
    signal clk_i_tx      : std_logic;               -- MMCM A CLKOUT0
    signal clk_i_rx      : std_logic;               -- MMCM B CLKOUT0

    signal clkfb_tx      : std_logic;               -- MMCM A self-feedback
    signal clkfb_rx      : std_logic;               -- MMCM B self-feedback
begin

    ---------------------------------------------------------------------------
    -- 200 MHz system clock -> BUFG -> sys_clk, also fed into MMCM A
    ---------------------------------------------------------------------------
    i_bufds_sys : IBUFDS
        port map (I => clk_p, IB => clk_n, O => clk_raw_sys);

    i_bufg_sys : BUFG
        port map (I => clk_raw_sys, O => sys_clk_int);

    sys_clk <= sys_clk_int;

    -- MMCM A : 200 MHz -> ~176.19 MHz (VCO 1233.3 MHz, CLKOUT0 = /7)
    i_mmcm_tx : MMCME2_BASE
        generic map (
            BANDWIDTH          => "OPTIMIZED",
            CLKFBOUT_MULT_F    => G_MULT_TX,
            CLKFBOUT_PHASE     => 0.0,
            CLKIN1_PERIOD      => G_CLKIN_PERIOD_TX,
            CLKOUT0_DIVIDE_F   => real(G_OUT0_DIV_TX),
            CLKOUT0_DUTY_CYCLE => 0.5,
            CLKOUT0_PHASE      => 0.0,
            DIVCLK_DIVIDE      => G_DIV_TX,
            REF_JITTER1        => 0.010
        )
        port map (
            CLKIN1     => sys_clk_int,
            CLKFBIN    => clkfb_tx,
            CLKFBOUT   => clkfb_tx,
            CLKFBOUTB  => open,
            CLKOUT0    => clk_i_tx,
            CLKOUT0B   => open,
            CLKOUT1    => open,
            CLKOUT1B   => open,
            CLKOUT2    => open,
            CLKOUT2B   => open,
            CLKOUT3    => open,
            CLKOUT3B   => open,
            CLKOUT4    => open,
            CLKOUT5    => open,
            CLKOUT6    => open,
            LOCKED     => locked_tx,
            PWRDWN     => '0',
            RST        => '0'
        );

    i_bufg_tx : BUFG
        port map (I => clk_i_tx, O => clk_tx);

    ---------------------------------------------------------------------------
    -- 156.25 MHz user clock -> MMCM B -> ~176.19 MHz
    ---------------------------------------------------------------------------
    i_bufds_user : IBUFDS
        port map (I => user_clk_p, IB => user_clk_n, O => clk_raw_user);

    -- MMCM B : 156.25 MHz -> ~176.19 MHz (VCO 1057.1 MHz, CLKOUT0 = /6)
    i_mmcm_rx : MMCME2_BASE
        generic map (
            BANDWIDTH          => "OPTIMIZED",
            CLKFBOUT_MULT_F    => G_MULT_RX,
            CLKFBOUT_PHASE     => 0.0,
            CLKIN1_PERIOD      => G_CLKIN_PERIOD_RX,
            CLKOUT0_DIVIDE_F   => real(G_OUT0_DIV_RX),
            CLKOUT0_DUTY_CYCLE => 0.5,
            CLKOUT0_PHASE      => 0.0,
            DIVCLK_DIVIDE      => G_DIV_RX,
            REF_JITTER1        => 0.010
        )
        port map (
            CLKIN1     => clk_raw_user,
            CLKFBIN    => clkfb_rx,
            CLKFBOUT   => clkfb_rx,
            CLKFBOUTB  => open,
            CLKOUT0    => clk_i_rx,
            CLKOUT0B   => open,
            CLKOUT1    => open,
            CLKOUT1B   => open,
            CLKOUT2    => open,
            CLKOUT2B   => open,
            CLKOUT3    => open,
            CLKOUT3B   => open,
            CLKOUT4    => open,
            CLKOUT5    => open,
            CLKOUT6    => open,
            LOCKED     => locked_rx,
            PWRDWN     => '0',
            RST        => '0'
        );

    i_bufg_rx : BUFG
        port map (I => clk_i_rx, O => clk_rx);

end architecture rtl;
