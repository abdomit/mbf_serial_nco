--------------------------------------------------------------------------------
-- uart_frame_tx : single-wire UART frame transmitter with CRC-16.
--
-- Simplified, self-contained, always-on version of the original test-link
-- transmitter, adapted to the MBF project:
--   * single clock domain (clk_i, mapped to dsp_clk), so there is no CDC and
--     no dependency on the colibri library;
--   * no Wishbone register slave (the CTRL/STATUS/BAUD/ERR* registers and
--     link_tx_regs are dropped);
--   * no inline error injector (tx_o is the clean serial line);
--   * always-on auto-loop: after the first data_valid_i pulse the last loaded
--     payload is re-sent continuously, re-latching data_i at the start of each
--     frame so the freshest value is always on the wire, with a fresh per-frame
--     sequence (loss detection is preserved).
--
--   Frame on the wire (each byte LSB-first, UART-framed) :
--     [ SFD ] [ PAYLOAD : N_DB bytes, MSB byte first ]
--             [ SEQ : N_SB bytes, MSB byte first ] [ CRC : N_CB bytes, MSB first ]
--
-- The payload comes in on the same clock domain (data_i + data_valid_i) and is
-- latched into data_reg on a data_valid_i pulse (or re-latched per frame during
-- auto-loop).  tx_o is the single-wire UART output.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart_frame_tx is
    generic (
        DATA_WIDTH  : integer := 48;
        CRC_WIDTH   : integer := 16;

        CRC_POLY    : std_logic_vector(15 downto 0) := x"1021";
        CRC_INIT    : std_logic_vector(15 downto 0) := x"FFFF";

        BAUD_WIDTH  : integer := 17;                 -- baudrate divider width
        SFD         : std_logic_vector(7 downto 0) := x"7E";
        GAP_CLOCKS  : integer := 96                  -- idle clk cycles between loop frames
    );
    port (
        clk_i       : in  std_logic;
        rstn_i      : in  std_logic;                 -- active low

        -- Payload to send (same clock domain as clk_i), delivered with a
        -- one-clock valid pulse.  In always-on auto-loop the transmitter only
        -- needs a single pulse to start, then keeps re-sending the payload.
        data_i       : in std_logic_vector(DATA_WIDTH-1 downto 0);
        data_valid_i : in std_logic;                 -- 1-cycle pulse: send data_i

        -- single UART wire out
        tx_o         : out std_logic
    );
end entity uart_frame_tx;

architecture rtl of uart_frame_tx is
    -- number of payload / sequence / CRC bytes in the frame (excl. the SFD byte)
    constant SEQ_WIDTH : integer := 16;                     -- per-frame sequence width
    constant N_DB      : integer := (DATA_WIDTH + 7) / 8;   -- payload bytes (6)
    constant N_SB      : integer := (SEQ_WIDTH + 7) / 8;    -- sequence bytes (2)
    constant N_CB      : integer := (CRC_WIDTH + 7) / 8;    -- CRC bytes (2)
    constant CRCF      : integer := DATA_WIDTH + SEQ_WIDTH; -- CRC fold width (64)
    constant N_B       : integer := 1 + N_DB + N_SB + N_CB; -- total bytes incl SFD (11)

    -- Fixed baud-rate divider (was the BAUD register, preset 0x10000).  With
    -- BAUD_WIDTH = 17 the divider covers the full 17-bit range.
    constant BAUD_CONST : std_logic_vector(BAUD_WIDTH-1 downto 0)
        := std_logic_vector(to_unsigned(16#10000#, BAUD_WIDTH));

    -- ---- frame serializer -------------------------------------------------
    signal baud_tick  : std_logic;
    signal baud8_tick : std_logic;                         -- unused here (TX needs 1x)
    signal uart_busy  : std_logic;
    signal tx_start   : std_logic;
    signal tx_byte    : std_logic_vector(7 downto 0);
    signal line_clean : std_logic;                          -- raw serial line

    signal data_reg   : std_logic_vector(DATA_WIDTH-1 downto 0) := (others => '0');
    signal seq_reg    : std_logic_vector(SEQ_WIDTH-1 downto 0)  := (others => '0');
    signal frame_cnt  : unsigned(SEQ_WIDTH-1 downto 0)          := (others => '0');
    signal crc_src    : std_logic_vector(CRCF-1 downto 0);      -- {data, seq} fold source
    signal crc_val    : std_logic_vector(CRC_WIDTH-1 downto 0);
    signal crc_ld     : std_logic;   -- crc_load pulse
    signal crc_shift  : std_logic;
    signal crc_in     : std_logic;

    type t_st is (IDLE, CRC_CALC, SEND_BYTE, WAIT_START, WAIT_SENT, GAP);
    signal fstate  : t_st := IDLE;
    signal cidx    : integer range 0 to CRCF := 0;
    signal bidx    : integer range 0 to N_B := 0;
    signal gap_cnt : integer range 0 to GAP_CLOCKS := 0;
begin

    ---------------------------------------------------------------------------
    -- UART baud generator (1x tick for the transmitter)
    ---------------------------------------------------------------------------
    i_baud : entity work.uart_baud_gen
        generic map (g_baud_acc_width => BAUD_WIDTH - 1)
        port map (
            clk_sys_i       => clk_i,
            rst_n_i         => rstn_i,
            baudrate_i      => BAUD_CONST,
            baud_tick_o     => baud_tick,
            baud8_tick_o    => baud8_tick
        );

    ---------------------------------------------------------------------------
    -- general-cores UART transmitter (byte-at-a-time)
    ---------------------------------------------------------------------------
    i_uart : entity work.uart_async_tx
        port map (
            clk_sys_i   => clk_i,
            rst_n_i     => rstn_i,
            baud_tick_i => baud_tick,
            txd_o       => line_clean,
            tx_start_p_i=> tx_start,
            tx_data_i   => tx_byte,
            tx_busy_o   => uart_busy
        );

    -- The line is the clean UART output (no error injector in this simplified
    -- always-on version).
    tx_o <= line_clean;

    ---------------------------------------------------------------------------
    -- CRC accumulator (bit-serial, MSB-first over the payload value)
    ---------------------------------------------------------------------------
    i_crc : entity work.crc16_ccitt
        generic map (
            CRC_WIDTH => CRC_WIDTH,
            CRC_POLY  => CRC_POLY,
            CRC_INIT  => CRC_INIT
        )
        port map (
            clk_i      => clk_i,
            rst_n_i    => rstn_i,
            crc_load   => crc_ld,
            crc_shift  => crc_shift,
            data_in    => crc_in,
            crc_out    => crc_val
        );

    -- CRC fold source : payload then sequence (48 + 16 = 64 bits).
    crc_src <= data_reg & seq_reg;

    ---------------------------------------------------------------------------
    -- Current byte : SFD first, then payload MSB-byte-first, then the sequence
    -- MSB-byte-first, then the CRC MSB-first
    ---------------------------------------------------------------------------
    process (bidx, data_reg, seq_reg, crc_val)
    begin
        case bidx is
            when 0          => tx_byte <= SFD;
            when 1          => tx_byte <= data_reg(47 downto 40);
            when 2          => tx_byte <= data_reg(39 downto 32);
            when 3          => tx_byte <= data_reg(31 downto 24);
            when 4          => tx_byte <= data_reg(23 downto 16);
            when 5          => tx_byte <= data_reg(15 downto 8);
            when 6          => tx_byte <= data_reg(7 downto 0);
            when 7          => tx_byte <= seq_reg(15 downto 8);
            when 8          => tx_byte <= seq_reg(7 downto 0);
            when 9          => tx_byte <= crc_val(15 downto 8);
            when 10         => tx_byte <= crc_val(7 downto 0);
            when others     => tx_byte <= x"00";
        end case;
    end process;

    ---------------------------------------------------------------------------
    -- Main TX FSM (always-on auto-loop, single clock domain)
    ---------------------------------------------------------------------------
    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rstn_i = '0' then
                fstate      <= IDLE;
                cidx        <= 0;
                bidx        <= 0;
                gap_cnt     <= 0;
                data_reg    <= (others => '0');
                seq_reg     <= (others => '0');
                frame_cnt   <= (others => '0');
                crc_ld      <= '0';
                crc_shift   <= '0';
                crc_in      <= '0';
                tx_start    <= '0';
            else
                crc_ld      <= '0';
                crc_shift   <= '0';
                tx_start    <= '0';

                case fstate is
                    when IDLE =>
                        if data_valid_i = '1' then
                            data_reg  <= data_i;
                            seq_reg   <= std_logic_vector(frame_cnt);
                            frame_cnt <= frame_cnt + 1;
                            crc_ld    <= '1';           -- load CRC_INIT
                            cidx      <= 0;
                            fstate    <= CRC_CALC;
                        end if;

                    when CRC_CALC =>
                        -- fold the 64 {payload, seq} bits MSB-first into the CRC
                        crc_shift <= '1';
                        crc_in    <= crc_src(CRCF-1 - cidx);
                        if cidx = CRCF-1 then
                            fstate <= SEND_BYTE;
                            bidx   <= 0;
                        else
                            cidx   <= cidx + 1;
                        end if;

                    when SEND_BYTE =>
                        tx_start <= '1';                -- present tx_byte + start
                        fstate   <= WAIT_START;

                    when WAIT_START =>
                        -- The UART latches tx_start one cycle late; keep it high
                        -- until the byte has actually started (busy), otherwise the
                        -- uart_busy=0 "done" check below fires before the byte runs.
                        if uart_busy = '1' then
                            tx_start <= '0';
                            fstate   <= WAIT_SENT;
                        end if;

                    when WAIT_SENT =>
                        if uart_busy = '0' then         -- byte fully sent
                            if bidx = N_B-1 then
                                -- auto-loop always on: idle the line for a CRC gap
                                -- then re-send with a FRESH sequence.
                                fstate  <= GAP;
                                gap_cnt <= 0;
                            else
                                bidx    <= bidx + 1;
                                fstate  <= SEND_BYTE;
                            end if;
                        end if;

                    when GAP =>
                        -- idle the line so a receiver can finish its CRC check,
                        -- then re-send the frame with a fresh payload and a fresh
                        -- per-frame sequence.  Re-latching data_i keeps the wire
                        -- streaming the most recent payload (loss detection works
                        -- because the sequence is still bumped per frame).
                        if gap_cnt = GAP_CLOCKS-1 then
                            fstate    <= CRC_CALC;
                            data_reg  <= data_i;
                            seq_reg   <= std_logic_vector(frame_cnt);
                            frame_cnt <= frame_cnt + 1;
                            crc_ld    <= '1';           -- load CRC_INIT (new fold)
                            cidx      <= 0;
                        else
                            gap_cnt <= gap_cnt + 1;
                        end if;

                    when others =>
                        fstate <= IDLE;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
