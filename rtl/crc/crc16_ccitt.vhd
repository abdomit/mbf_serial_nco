-------------------------------------------------------------------------------
-- crc16_ccitt : generic bit-serial CRC LFSR (default CRC-16/CCITT-FALSE).
--
-- A re-usable, portable bit-at-a-time CRC block.  It has no dependency on any
-- vendor primitive or library, so it can be dropped into a different project
-- as-is.  The polynomial / init value / width are generics; the default
-- (0x1021, 0xFFFF, width 16) is CRC-16/CCITT-FALSE, verified against the
-- standard check value 0x29B1 for the ASCII message "123456789".
--
-- The shift order is MSB-first (the data bit presented on data_i is the next
-- (more significant) bit of the message), which is the natural order for the
-- serial single-wire link in this project.  It is intended to be clocked once
-- per message bit.
--
--   crc_load   : pulse -> load crc_reg with CRC_INIT (start of a message)
--   crc_shift  : pulse -> fold data_i into crc_reg (one message bit)
-------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity crc16_ccitt is
    generic (
        CRC_WIDTH : integer := 16;                           -- 16-bit CRC
        CRC_POLY  : std_logic_vector(15 downto 0) := x"1021"; -- x^16+x^12+x^5+1
        CRC_INIT  : std_logic_vector(15 downto 0) := x"FFFF"
    );
    port (
        clk_i      : in  std_logic;
        rst_n_i    : in  std_logic;                          -- active low
        crc_load   : in  std_logic;                          -- load CRC_INIT value
        crc_shift  : in  std_logic;                          -- fold one data bit
        data_in    : in  std_logic;                          -- bit to fold in
        crc_out    : out std_logic_vector(CRC_WIDTH-1 downto 0)
    );
end entity crc16_ccitt;

architecture rtl of crc16_ccitt is
    signal crc_reg : std_logic_vector(CRC_WIDTH-1 downto 0);
begin

    process (clk_i)
        variable fb  : std_logic;
        variable nxt : std_logic_vector(CRC_WIDTH-1 downto 0);
    begin
        if rising_edge(clk_i) then
            if rst_n_i = '0' then
                crc_reg <= (others => '0');
            elsif crc_load = '1' then
                crc_reg <= CRC_INIT;
            elsif crc_shift = '1' then
                -- MSB-first (left shifting) LFSR:
                --   fb    = data_in XOR crc_reg(MSB)
                --   crc   = (crc << 1), then XOR the polynomial on feedback
                fb := data_in xor crc_reg(CRC_WIDTH-1);
                nxt := (crc_reg(CRC_WIDTH-2 downto 0) & '0');
                if fb = '1' then
                    nxt := nxt xor CRC_POLY;
                end if;
                crc_reg <= nxt;
            end if;
        end if;
    end process;

    crc_out <= crc_reg;

end architecture rtl;
