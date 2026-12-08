--------------------------------------------------------------------------------
-- frequency_measure : wrap colibri.frequency_counter into a clean interface.
--
-- colibri.frequency_counter measures each input clock against a known reference
-- (sys_clk) and returns its frequency in Hz.  It is parameterised over the
-- VHDL-2008 uns_array_t output type, which would otherwise leak an
-- unbounded-array type into the top level.  This wrapper hides that by exposing
-- plain std_logic_vector outputs, so the top only sees scalar buses.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library colibri;
use colibri.types.all;

entity frequency_measure is
    generic (
        CLK_REF_FREQ_HZ : positive := 200_000_000;  -- sys_clk (U6, 200 MHz)
        SAMPLE_FREQ_HZ  : positive := 16            -- sample window -> Hz directly
    );
    port (
        clk_ref_i  : in  std_logic;                 -- reference clock (sys_clk)
        reset_i    : in  std_logic;                 -- active-high (not rst_sys_n)
        clk_tx_i    : in  std_logic;                 -- clock under measurement (TX)
        clk_rx_i    : in  std_logic;                 -- clock under measurement (RX)
        freq_tx_o   : out std_logic_vector(31 downto 0);  -- clk_tx frequency (Hz)
        freq_rx_o   : out std_logic_vector(31 downto 0);  -- clk_rx frequency (Hz)
        valid_tx_o  : out std_logic;                 -- fresh clk_tx measurement
        valid_rx_o  : out std_logic                  -- fresh clk_rx measurement
    );
end entity frequency_measure;

architecture rtl of frequency_measure is
    signal freq_data  : uns_array_t(0 to 1)(31 downto 0);
    signal freq_valid : std_logic_vector(1 downto 0);
begin
    i_freq : entity colibri.frequency_counter
        generic map (
            g_CLK_REF_FREQ_HZ => CLK_REF_FREQ_HZ,
            g_NUM_CLOCKS      => 2,
            g_DATA_WIDTH      => 32,
            g_SAMPLE_FREQ_HZ  => SAMPLE_FREQ_HZ
        )
        port map (
            clk_ref_i     => clk_ref_i,
            reset_i       => reset_i,
            clk_meas_i(0) => clk_tx_i,
            clk_meas_i(1) => clk_rx_i,
            freq_data_o   => freq_data,
            freq_valid_o  => freq_valid
        );

    freq_tx_o  <= std_logic_vector(freq_data(0));
    freq_rx_o  <= std_logic_vector(freq_data(1));
    valid_tx_o <= freq_valid(0);
    valid_rx_o <= freq_valid(1);
end architecture rtl;
