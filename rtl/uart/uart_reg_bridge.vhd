--------------------------------------------------------------------------------
-- uart_reg_bridge : UART <-> Wishbone bridge for the register map.
--
-- Receives a fixed binary command protocol over UART and issues a single
-- Wishbone (32-bit) cycle to the register map, then sends a response.  It is a
-- Wishbone master and the register map is the slave.
--
-- Protocol (big-endian data, MSB first):
--
--   Read   command: [0x5A][0x02][ADDR_H][ADDR_L]
--   Read   reply  : [0x5A][0x02][ADDR_H][ADDR_L][STATUS]
--                    [D31..24][D23..16][D15..8][D7..0]
--
--   Write  command: [0x5A][0x01][ADDR_H][ADDR_L]
--                    [D31..24][D23..16][D15..8][D7..0]
--   Write  reply  : [0x5A][0x01][ADDR_H][ADDR_L][STATUS]
--
--   ADDR_H : high byte of the 16-bit register byte address.
--   ADDR_L : low  byte of the 16-bit register byte address.
--   STATUS : 0x00 = OK, 0x01 = Wishbone bus error.
--
-- One command is processed at a time; bytes received while a response is being
-- transmitted are not buffered (a simple control interface).
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

entity uart_reg_bridge is
    port (
        clk_i      : in  std_logic;
        rst_n_i    : in  std_logic;                       -- active-low reset

        -- Wishbone master (general-cores struct interface).  The 8-bit byte
        -- address is placed in the low bits of the 32-bit `adr` field.
        wb_out     : out t_wishbone_master_out;
        wb_in      : in  t_wishbone_master_in;

        -- UART to the host
        rx_byte_i  : in  std_logic_vector(7 downto 0);
        rx_valid_i : in  std_logic;
        tx_byte_o  : out std_logic_vector(7 downto 0);
        tx_start_o : out std_logic;
        tx_busy_i  : in  std_logic;
        tx_done_i  : in  std_logic
    );
end entity uart_reg_bridge;

architecture rtl of uart_reg_bridge is
    constant SOP    : std_logic_vector(7 downto 0) := x"5A";
    constant CMD_WR : std_logic_vector(7 downto 0) := x"01";
    constant CMD_RD : std_logic_vector(7 downto 0) := x"02";

    type t_state is (IDLE, CMD, ADDR_H, ADDR_L, DATA, WB, TX, TX_WAIT);
    signal state    : t_state := IDLE;

    signal addr_r   : std_logic_vector(15 downto 0) := x"0000";
    signal data_r   : std_logic_vector(31 downto 0) := (others => '0');
    signal ndata    : integer range 0 to 4 := 0;
    signal nresp    : integer range 0 to 9 := 0;
    signal resp_rd  : boolean := false;                  -- true = read (9 bytes)
    signal resp_len : integer range 0 to 9 := 0;
    signal status_r : std_logic_vector(7 downto 0) := x"00";

    signal wb_cyc   : std_logic := '0';
    signal wb_stb   : std_logic := '0';
    signal wb_we    : std_logic := '0';
    signal wb_adr   : std_logic_vector(15 downto 0) := (others => '0');
    signal wb_sel   : std_logic_vector(3 downto 0) := "1111";
    signal wb_dat   : std_logic_vector(31 downto 0) := (others => '0');

    signal tx_byte    : std_logic_vector(7 downto 0) := x"00";
    signal tx_start   : std_logic := '0';
    signal tx_started : std_logic := '0';   -- a byte is being transmitted

    -- Byte index of a response.  Read replies are 9 bytes, write replies 5.
    function resp_byte(idx     : integer;
                       rd      : boolean;
                       addr    : std_logic_vector(15 downto 0);
                       status  : std_logic_vector(7 downto 0);
                       data    : std_logic_vector(31 downto 0))
        return std_logic_vector is
    begin
        case idx is
            when 0     => return SOP;
            when 1     => if rd then return CMD_RD; else return CMD_WR; end if;
            when 2     => return addr(15 downto 8);
            when 3     => return addr(7 downto 0);
            when 4     => return status;
            when 5     => return data(31 downto 24);
            when 6     => return data(23 downto 16);
            when 7     => return data(15 downto 8);
            when 8     => return data(7 downto 0);
            when others => return x"00";
        end case;
    end function resp_byte;

begin

    -- Wishbone master outputs (general-cores struct record).  The 16-bit byte
    -- address sits in the low 16 bits of the address bus; the upper bits are
    -- zero.
    wb_out.cyc             <= wb_cyc;
    wb_out.stb             <= wb_stb;
    wb_out.we              <= wb_we;
    wb_out.adr(15 downto 0)  <= wb_adr;
    wb_out.adr(31 downto 16) <= (others => '0');
    wb_out.sel             <= wb_sel;
    wb_out.dat             <= wb_dat;

    tx_byte_o  <= tx_byte;
    tx_start_o <= tx_start;

    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rst_n_i = '0' then
                state    <= IDLE;
                addr_r   <= x"0000";
                data_r   <= (others => '0');
                ndata    <= 0;
                nresp    <= 0;
                resp_rd  <= false;
                resp_len <= 0;
                status_r <= x"00";
                wb_cyc   <= '0';
                wb_stb   <= '0';
                wb_we    <= '0';
                wb_adr   <= (others => '0');
                wb_dat   <= (others => '0');
                tx_byte    <= x"00";
                tx_start   <= '0';
                tx_started <= '0';
            else
                -- Defaults overridden by the active state.
                wb_cyc   <= '0';
                wb_stb   <= '0';
                tx_start <= '0';

                case state is
                    when IDLE =>
                        if rx_valid_i = '1' then
                            if rx_byte_i = SOP then
                                state <= CMD;
                            end if;
                        end if;

                    when CMD =>
                        if rx_valid_i = '1' then
                            if rx_byte_i = CMD_RD then
                                resp_rd <= true;
                                state    <= ADDR_H;
                            elsif rx_byte_i = CMD_WR then
                                resp_rd <= false;
                                ndata    <= 0;
                                state    <= ADDR_H;
                            else
                                state    <= IDLE;         -- invalid command
                            end if;
                        end if;

                    when ADDR_H =>
                        if rx_valid_i = '1' then
                            addr_r(15 downto 8) <= rx_byte_i;
                            state <= ADDR_L;
                        end if;

                    when ADDR_L =>
                        if rx_valid_i = '1' then
                            addr_r(7 downto 0) <= rx_byte_i;
                            if resp_rd then
                                -- Read: request data from the register map.
                                resp_len <= 9;
                                wb_we    <= '0';
                                state    <= WB;
                            else
                                -- Write: collect 4 data bytes (MSB first).
                                resp_len <= 5;
                                data_r   <= (others => '0');
                                state    <= DATA;
                            end if;
                        end if;

                    when DATA =>
                        if rx_valid_i = '1' then
                            data_r <= data_r(23 downto 0) & rx_byte_i;
                            if ndata = 3 then              -- all 4 bytes received
                                wb_dat <= data_r(23 downto 0) & rx_byte_i;
                                wb_we  <= '1';
                                state  <= WB;
                            else
                                ndata <= ndata + 1;
                            end if;
                        end if;

                    when WB =>
                        wb_cyc  <= '1';
                        wb_stb  <= '1';
                        wb_adr  <= addr_r;
                        wb_sel  <= "1111";
                        if wb_in.ack = '1' then
                            status_r   <= x"00";
                            if wb_we = '0' then
                                data_r <= wb_in.dat;        -- latched read data
                            end if;
                            wb_cyc     <= '0';
                            wb_stb     <= '0';
                            tx_started <= '0';
                            nresp      <= 0;
                            state      <= TX;
                        elsif wb_in.err = '1' then
                            status_r   <= x"01";
                            wb_cyc     <= '0';
                            wb_stb     <= '0';
                            tx_started <= '0';
                            nresp      <= 0;
                            state      <= TX;
                        end if;

                    when TX =>
                        if tx_started = '0' then
                            -- Post the next response byte (wait for TX idle first).
                            if tx_busy_i = '0' then
                                tx_byte    <= resp_byte(nresp, resp_rd, addr_r,
                                                        status_r, data_r);
                                tx_start   <= '1';
                                tx_started <= '1';
                            end if;
                        else
                            tx_start <= '0';
                            -- Advance on byte-complete (o_TX_Done is a 1-cycle
                            -- pulse; o_TX_Active lags it, so use this one).
                            if tx_done_i = '1' then
                                tx_started <= '0';
                                if nresp >= resp_len - 1 then  -- last byte sent
                                    state <= TX_WAIT;
                                else
                                    nresp <= nresp + 1;
                                end if;
                            end if;
                        end if;

                    when TX_WAIT =>
                        if tx_busy_i = '0' then
                            state <= IDLE;
                        end if;

                    when others =>
                        state <= IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
