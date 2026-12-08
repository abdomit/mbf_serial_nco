--------------------------------------------------------------------------------
-- mbf_serial_nco_sys_regs_wrapper : self-contained system-identity register module.
--
-- Bundles the Cheby-generated mbf_serial_nco_sys_regs Wishbone slave together with the
-- read-only inputs the map exposes but does not generate itself: a fixed design
-- IDENT, a VERSION, and the build-info constants (C_GIT_SHA / C_GIT_DIRTY from
-- build_info_pkg, generated from the git state) exposed as GIT_REV / GIT_DIRTY.
-- (The measured clk_tx / clk_rx clock frequencies now live in `board_ctrl_regs`.)
-- The received payload is no longer surfaced as system registers (the RX data
-- statistics in `link_stats` observe the RX data plane directly); the TX payload
-- comes from the signal generator (`link_gen_regs`), not from this map.  The
-- values are all sys_clk-domain signals, so the wrapper simply presents them to
-- the RMM; the parent (mbf_serial_nco_top) sees the Wishbone slave port.
--
-- The generated map uses relative offsets and decodes them by its own address
-- wrapping (the decoder reads wb_i.adr(5 downto 2)), so the 0x40-aligned base is
-- removed automatically -- no BASE_ADDR subtraction.  wb_i is fed straight
-- through to the map, which self-errors on any unmatched word offset.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;
use work.build_info_pkg.all;    -- C_GIT_SHA / C_GIT_DIRTY (generated)

entity mbf_serial_nco_sys_regs_wrapper is
    port (
        clk_i   : in  std_logic;
        rst_n_i : in  std_logic;

        wb_i    : in  t_wishbone_slave_in;
        wb_o    : out t_wishbone_slave_out;

        -- UART-frame link topology (sys_clk, from the LOOPBACK register):
        -- '0' = external single-wire link on the USER SMA GPIO connectors,
        -- '1' = internal loopback (uart_frame_tx.tx_o -> uart_frame_rx.rx_i).
        loopback_o : out std_logic
    );
end entity mbf_serial_nco_sys_regs_wrapper;

architecture rtl of mbf_serial_nco_sys_regs_wrapper is
begin
    -- Cheby-generated register map (Wishbone slave, relative offsets).  The map
    -- self-decodes at its 0x40-aligned base via the Cheby address wrapping, so
    -- wb_i is passed straight through (no BASE_ADDR subtraction).
    i_regs : entity work.mbf_serial_nco_sys_regs
        port map (
            rst_n_i          => rst_n_i,
            clk_i            => clk_i,
            wb_i             => wb_i,
            wb_o             => wb_o,
            IDENT_i          => x"00545831",           -- "TX1"
            VERSION_i        => x"00010000",           -- 1.0.0
            LOOPBACK_loopback_o => loopback_o,
            GIT_REV_i        => C_GIT_SHA,
            GIT_DIRTY_dirty_i => C_GIT_DIRTY
        );

end architecture rtl;
