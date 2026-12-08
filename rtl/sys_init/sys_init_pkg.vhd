--------------------------------------------------------------------------------
-- sys_init_pkg : types for the generic one-shot Wishbone init master.
--
-- Defines the register-write table that `sys_init` walks at power-up.  Being a
-- pure data type, any number of writes (to ANY crossbar slave) can be listed -
-- to perform "other initialization" just append more (addr, data) rows.  No
-- entity logic changes.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

package sys_init_pkg is

    -- A single Wishbone register write: absolute byte address + 32-bit data.
    -- Addresses are the SAME absolute byte addresses the UART host uses, so the
    -- crossbar decodes them and strips the base exactly like a host access.
    type t_wb_write is record
        addr : std_logic_vector(31 downto 0);
        data : std_logic_vector(31 downto 0);
    end record;

    -- Unconstrained array of writes; the length (G_WRITES'length) is bound at
    -- instantiation, so an arbitrary number of writes is accepted.
    type t_wb_write_array is array (natural range <>) of t_wb_write;

end package sys_init_pkg;
