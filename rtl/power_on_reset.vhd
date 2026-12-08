--------------------------------------------------------------------------------
-- power_on_reset : system-domain power-on reset generator.
--
-- Drives the active-low reset for the whole sys_clk domain for ~16 sys_clk
-- cycles after configuration, so the Wishbone / register logic and the CDC
-- primitives come up in a known state.  The two ~176.19 MHz domains use their own
-- MMCM-locked resets (rst_tx_n/rst_rx_n = locked_tx/locked_rx, see the top level).
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity power_on_reset is
    port (
        clk_i   : in  std_logic;   -- sys_clk
        rst_n_o : out std_logic    -- active-low power-on reset
    );
end entity power_on_reset;

architecture rtl of power_on_reset is
    signal rst_cnt : integer range 0 to 31 := 0;
    signal rst_sys : std_logic := '0';
begin
    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rst_cnt /= 15 then
                rst_cnt <= rst_cnt + 1;
                rst_sys <= '1';
            else
                rst_sys <= '0';
            end if;
        end if;
    end process;

    rst_n_o <= not rst_sys;
end architecture rtl;
