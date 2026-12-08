--------------------------------------------------------------------------------
-- sys_init : generic one-shot Wishbone register-write init master.
--
-- A reusable "power-up initialisation" block.  It owns a Wishbone master and,
-- once released from reset, walks a table of register writes (G_WRITES) driving
-- them onto the crossbar exactly like a host access, so anything on the bus can
-- be configured automatically at boot.  It is used one-shot: it finishes and
-- hands the bus back (muxed in the top level), never granting again afterwards.
--
-- Two configurable delays (in sys_clk cycles):
--   G_START_DELAY : wait before the first write (e.g. to let an IDELAYCTRL or
--                   an external PLL settle),
--   G_WRITE_GAP   : wait between consecutive writes (must exceed the longest
--                   slave transaction, e.g. the 32-bit ADF4351 SPI shift, so
--                   consecutive SPI_GO pulses never overlap).
--
-- The table is a generic so it can be extended with any number of init writes
-- (to any slave).  Adding "other initialization" = appending (addr, data) rows.
--
-- Only writes are performed; the read path (wb_master_i.dat) is unused.  The
-- transaction is CLASSIC Wishbone: single 32-bit word write, all four byte
-- lanes active (sel = "1111"), ~active-low reset.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.wishbone_pkg.all;
use work.sys_init_pkg.all;

entity sys_init is
    generic (
        -- Cycles to wait in S_IDLE before issuing the first write.
        G_START_DELAY : positive := 2000;
        -- Cycles to wait between consecutive writes.
        G_WRITE_GAP   : positive := 2000;
        -- The init write sequence: absolute byte address + 32-bit data.
        G_WRITES      : t_wb_write_array
    );
    port (
        clk_i       : in  std_logic;
        rst_n_i     : in  std_logic;

        -- '1' to run the sequence once released from reset.  Keep '1' for a
        -- pure auto-start-on-boot; drive it from a register to re-trigger.
        en_i        : in  std_logic := '1';

        -- Wishbone master (single master into the top-level crossbar via the
        -- boot mux; see mbf_serial_nco_top).
        wb_master_o : out t_wishbone_master_out;
        wb_master_i : in  t_wishbone_master_in;

        -- Status: busy_o high while the sequence is running, done_o sticky when
        -- the last write has been acknowledged.
        busy_o      : out std_logic;
        done_o      : out std_logic
    );
end entity sys_init;

architecture rtl of sys_init is
    type t_state is (S_IDLE, S_WRITE, S_GAP, S_DONE);

    constant c_num_writes : natural := G_WRITES'length;

    signal state     : t_state := S_IDLE;
    signal idx       : natural := 0;
    signal wait_cnt  : unsigned(31 downto 0) := (others => '0');
    signal init_done : std_logic := '0';

    -- Registered Wishbone master outputs (drive the bus only during a write).
    signal wb_cyc    : std_logic := '0';
    signal wb_stb    : std_logic := '0';
    signal wb_we     : std_logic := '0';
    signal wb_adr    : t_wishbone_address    := (others => '0');
    signal wb_sel    : t_wishbone_byte_select := (others => '1');  -- all 4 bytes
    signal wb_dat    : t_wishbone_data       := (others => '0');
begin

    wb_master_o.cyc <= wb_cyc;
    wb_master_o.stb <= wb_stb;
    wb_master_o.adr <= wb_adr;
    wb_master_o.sel <= wb_sel;
    wb_master_o.we  <= wb_we;
    wb_master_o.dat <= wb_dat;

    busy_o <= '0' when init_done = '1' else '1';
    done_o <= init_done;

    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rst_n_i = '0' then
                state     <= S_IDLE;
                idx       <= 0;
                wait_cnt  <= (others => '0');
                init_done <= '0';
                wb_cyc    <= '0';
                wb_stb    <= '0';
                wb_we     <= '0';
                wb_adr    <= (others => '0');
                wb_dat    <= (others => '0');
            else
                case state is
                    -- Wait en_i and the configurable start delay before writing.
                    when S_IDLE =>
                        wb_cyc <= '0';
                        wb_stb <= '0';
                        wb_we  <= '0';
                        if en_i = '1' then
                            if wait_cnt >= to_unsigned(G_START_DELAY, wait_cnt'length) then
                                if c_num_writes = 0 then
                                    state <= S_DONE;
                                else
                                    idx   <= 0;
                                    state <= S_WRITE;
                                end if;
                            else
                                wait_cnt <= wait_cnt + 1;
                            end if;
                        end if;

                    -- Present one register write until it is acknowledged.
                    when S_WRITE =>
                        wb_cyc <= '1';
                        wb_stb <= '1';
                        wb_we  <= '1';
                        wb_adr <= G_WRITES(idx).addr;
                        wb_dat <= G_WRITES(idx).data;
                        if (wb_master_i.ack = '1' or wb_master_i.err = '1')
                                and wb_master_i.stall = '0' then
                            wb_cyc <= '0';
                            wb_stb <= '0';
                            wb_we  <= '0';
                            if idx + 1 >= c_num_writes then
                                state <= S_DONE;
                            else
                                idx      <= idx + 1;
                                wait_cnt <= (others => '0');
                                state    <= S_GAP;
                            end if;
                        end if;

                    -- Inter-write delay.
                    when S_GAP =>
                        wb_cyc <= '0';
                        wb_stb <= '0';
                        wb_we  <= '0';
                        if wait_cnt >= to_unsigned(G_WRITE_GAP, wait_cnt'length) then
                            wait_cnt <= (others => '0');
                            state    <= S_WRITE;
                        else
                            wait_cnt <= wait_cnt + 1;
                        end if;

                    when S_DONE =>
                        wb_cyc    <= '0';
                        wb_stb    <= '0';
                        wb_we     <= '0';
                        init_done <= '1';
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
