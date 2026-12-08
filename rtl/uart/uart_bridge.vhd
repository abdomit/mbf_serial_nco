--------------------------------------------------------------------------------
-- uart_bridge : single UART <-> Wishbone front-end.
--
-- Wraps the general-cores async UART transceivers (uart_async_rx / uart_async_tx
-- + uart_baud_gen) and the binary register protocol (uart_reg_bridge) behind one
-- entity, so the top level only instantiates this component.
--
--   clk_i / rst_n_i : system clock + active-low reset
--   uart_rx_i       : serial input  from the on-board CP2103 USB-UART (pin M19)
--   uart_tx_o       : serial output to   the on-board CP2103 USB-UART (pin K24)
--   wb_out / wb_in  : Wishbone master to the register slave below
--   rx_valid_o      : one-cycle pulse when a byte is received
--   tx_busy_o       : UART transmitter busy
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;

entity uart_bridge is
    generic (
        CLK_FREQ  : integer := 200_000_000;
        BAUD_RATE : integer := 115_200
    );
    port (
        clk_i      : in  std_logic;
        rst_n_i    : in  std_logic;                     -- active low

        uart_rx_i  : in  std_logic;
        uart_tx_o  : out std_logic;

        wb_out     : out t_wishbone_master_out;         -- -> crossbar
        wb_in      : in  t_wishbone_master_in;

        rx_valid_o : out std_logic;                     -- byte received (1-cycle)
        tx_busy_o  : out std_logic                      -- transmitter busy
    );
end entity uart_bridge;

architecture rtl of uart_bridge is
    -- uart_baud_gen uses a fractional accumulator of width g_baud_acc_width+1
    -- (accumulator bit g_baud_acc_width is the 8x baud tick).  The 8x-tick
    -- increment is inc = (BAUD_RATE*4096 + (CLK_FREQ/256)) / (CLK_FREQ/128)
    -- (= 302 for 200 MHz / 115200).
    constant g_BAUD_ACC_WIDTH : integer := 16;
    constant c_baudrate : integer :=
        (BAUD_RATE * 4096 + (CLK_FREQ / 256)) / (CLK_FREQ / 128);

    signal baud_tick  : std_logic;    -- 1x baud   -> TX
    signal baud8_tick : std_logic;    -- 8x baud   -> RX

    signal rx_byte   : std_logic_vector(7 downto 0);
    signal rx_valid  : std_logic;
    signal tx_byte   : std_logic_vector(7 downto 0);
    signal tx_start  : std_logic;
    signal tx_busy   : std_logic;
    signal tx_busy_d : std_logic;
    signal tx_done   : std_logic;     -- tx_busy falling edge = byte complete
begin

    -- Baud generator: produce the 1x/8x baud ticks from the system clock.
    i_baud_gen : entity work.uart_baud_gen
        generic map (
            g_baud_acc_width => g_BAUD_ACC_WIDTH
        )
        port map (
            clk_sys_i    => clk_i,
            rst_n_i      => rst_n_i,
            baudrate_i   => std_logic_vector(to_unsigned(c_baudrate,
                                                       g_BAUD_ACC_WIDTH + 1)),
            baud_tick_o  => baud_tick,
            baud8_tick_o => baud8_tick
        );

    -- general-cores async UART receiver (8x-oversampled, LSB first).
    i_uart_rx : entity work.uart_async_rx
        port map (
            clk_sys_i    => clk_i,
            rst_n_i      => rst_n_i,
            baud8_tick_i => baud8_tick,
            rxd_i        => uart_rx_i,
            rx_ready_o   => rx_valid,
            rx_error_o   => open,
            rx_data_o    => rx_byte
        );

    -- general-cores async UART transmitter.
    i_uart_tx : entity work.uart_async_tx
        port map (
            clk_sys_i    => clk_i,
            rst_n_i      => rst_n_i,
            baud_tick_i  => baud_tick,
            txd_o        => uart_tx_o,
            tx_start_p_i => tx_start,
            tx_data_i    => tx_byte,
            tx_busy_o    => tx_busy
        );

    -- general-cores has no "byte complete" pulse; derive one from the falling
    -- edge of tx_busy so the bridge can advance multi-byte replies.
    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rst_n_i = '0' then
                tx_busy_d <= '0';
            else
                tx_busy_d <= tx_busy;
            end if;
        end if;
    end process;
    tx_done <= tx_busy_d and not tx_busy;

    -- UART <-> Wishbone register bridge (Wishbone master).  Its master port
    -- goes straight out of this wrapper to the crossbar slave port.
    i_bridge : entity work.uart_reg_bridge
        port map (
            clk_i      => clk_i,
            rst_n_i    => rst_n_i,
            wb_out     => wb_out,
            wb_in      => wb_in,
            rx_byte_i  => rx_byte,
            rx_valid_i => rx_valid,
            tx_byte_o  => tx_byte,
            tx_start_o => tx_start,
            tx_busy_i  => tx_busy,
            tx_done_i  => tx_done
        );

    rx_valid_o <= rx_valid;
    tx_busy_o  <= tx_busy;

end architecture rtl;
