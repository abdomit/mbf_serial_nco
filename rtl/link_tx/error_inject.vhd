-------------------------------------------------------------------------------
-- error_inject : single-wire UART frame error injector (inline between TX and RX).
--
-- Sits in the **clk_tx (TX) domain**, inline on the internal loopback wire
-- between uart_frame_tx.tx_o and the line the uart_frame_rx sees.  When enabled
-- it deliberately corrupts the line to simulate a faulty transmission, so the
-- receiver's own detection (crc_err / frame_err) can be exercised and measured.
--
-- Two injection styles (selected with style_i) :
--   * single-shot : once armed (trig_i pulse), corrupt exactly one randomly
--     chosen bit of the NEXT transmitted frame, then pulse done_o.  The target
--     bit is picked so the result is deterministic in class:
--         - class flip  -> a data/CRC bit  -> CRC-16 mismatch   (crc_err)
--         - class frame -> a stop bit      -> UART framing error (frame_err)
--     The frame is anchored to the TX's `busy_o` rising edge (frame start) and
--     the SFD start bit (first falling edge), then counted with the same
--     baud-tick the transmitter uses, so the injected bit lands exactly on the
--     intended bit-time.  Requires busy to RISE after arming; the always-on
--     transmitter's busy only rises once at stream start, so a single-shot must be
--     armed before the link starts — use continuous style for a running stream.
--   * continuous  : on every bit-time, corrupt with probability rate_i/2^32.
--     No frame knowledge needed; produces a stream of bit errors (noise).
--
-- Two corruption classes (selected with cls_i) :
--   * flip  (0) : XOR the line for the corrupted bit-time (data bit flips).
--   * frame (1) : drive the line LOW for the corrupted bit-time (framing error).
--
-- Control/status (and the single-shot completion) cross the sys_clk <-> clk_tx
-- boundary in the wrapper using the same colibri CDC primitives (level synchro for
-- en/class/style/rate, synchro_pulse for trigger and done), so this module needs no
-- new clock-group / constraint entries (clk_tx is already async).
-------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity error_inject is
    generic (
        BAUD_WIDTH : integer := 17;               -- baudrate_i width (matches frame_tx)
        N_BYTES    : integer := 9;                -- bytes per frame = 1 SFD + payload + CRC
        LFSR_WIDTH : integer := 32                -- randomness source width
    );
    port (
        clk_i     : in  std_logic;                -- clk_tx (TX domain)
        rst_n_i   : in  std_logic;                -- active low

        baud_i    : in  std_logic_vector(BAUD_WIDTH-1 downto 0);
        tx_i      : in  std_logic;                -- true TX wire (uart_frame_tx.tx_o)
        busy_i    : in  std_logic;                -- uart_frame_tx.busy_o (frame active)
        out_o     : out std_logic;                -- corrupted line (to uart_frame_rx)

        en_i      : in  std_logic;                -- 1 = injection enabled
        cls_i     : in  std_logic;                -- 0 = bit-flip, 1 = framing
        style_i   : in  std_logic;                -- 0 = single-shot, 1 = continuous
        trig_i    : in  std_logic;                -- 1-cycle pulse: arm a single-shot
        rate_i    : in  std_logic_vector(31 downto 0);  -- continuous probability /2^32

        done_o    : out std_logic                 -- 1-cycle pulse after a single-shot
    );
end entity error_inject;

architecture rtl of error_inject is
    -- uart_async_tx emits one byte in 12 bit-times (all aligned to the TX baud
    -- tick that this module shares) : 0=start, then 8 data bits, then the
    -- stop bit, then a single trailing/idle-high bit before the next byte.
    --   slot within byte : 0=start, 1..8=data bits, 9=stop, 10=trail, 11=idle
    constant BYTE_PERIOD  : integer := 12;
    constant STOP_SLOT    : integer := 9;          -- stop bit slot within a byte

    signal bit_tick  : std_logic;

    signal lfsr        : unsigned(LFSR_WIDTH-1 downto 0) := (others => '1');
    signal line_prev   : std_logic := '1';
    signal busy_prev   : std_logic := '0';
    signal busy_rise   : std_logic;
    signal falling     : std_logic;

    signal armed        : std_logic := '0';
    signal wait_frame   : std_logic := '0';
    signal frame_active : std_logic := '0';
    signal slot_cnt     : unsigned(6 downto 0) := (others => '0');
    signal target_slot  : unsigned(6 downto 0) := (others => '0');
    signal corrupting   : std_logic := '0';
    signal done         : std_logic := '0';

    -- Combinational target bit-time (random, class-consistent) inside the frame.
    signal target_cmb   : unsigned(6 downto 0);
begin

    ---------------------------------------------------------------------------
    -- Baud generator (same divider & domain as the TX, so bit_tick identifies
    -- the transmitter's own bit-times).
    ---------------------------------------------------------------------------
    i_baud : entity work.uart_baud_gen
        generic map (g_baud_acc_width => BAUD_WIDTH - 1)
        port map (
            clk_sys_i    => clk_i,
            rst_n_i      => rst_n_i,
            baudrate_i   => baud_i,
            baud_tick_o  => bit_tick,
            baud8_tick_o => open
        );

    ---------------------------------------------------------------------------
    -- Random target bit-time.  The position is randomised (user choice) but
    -- restricted so the result is class-consistent:
    --   * flip  : choose a byte 1..N_BYTES-1 and a data bit -> CRC error.
    --   * frame : choose a byte 1..N_BYTES-1 stop bit      -> framing error.
    -- Byte 0 (SFD) is skipped so the frame is always recognised before the error.
    ---------------------------------------------------------------------------
    process (cls_i, lfsr)
        variable b, k : integer;
    begin
        b := 1 + (to_integer(lfsr(2 downto 0)) mod (N_BYTES - 1));   -- 1 .. N_BYTES-1
        if cls_i = '0' then
            k := 1 + (to_integer(lfsr(5 downto 3)) mod 8);           -- 1 .. 8 (data bit)
            target_cmb <= to_unsigned(b * BYTE_PERIOD + k, 7);
        else
            target_cmb <= to_unsigned(b * BYTE_PERIOD + STOP_SLOT, 7); -- stop bit
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Injection FSM (clk_tx)
    ---------------------------------------------------------------------------
    process (clk_i)
    begin
        if rising_edge(clk_i) then
            if rst_n_i = '0' then
                lfsr         <= (others => '1');
                line_prev    <= '1';
                busy_prev    <= '0';
                armed        <= '0';
                wait_frame   <= '0';
                frame_active <= '0';
                slot_cnt     <= (others => '0');
                target_slot  <= (others => '0');
                corrupting   <= '0';
                done         <= '0';
            else
                lfsr     <= lfsr(LFSR_WIDTH-2 downto 0)
                            & (lfsr(LFSR_WIDTH-1) xor lfsr(LFSR_WIDTH-11)
                               xor lfsr(LFSR_WIDTH-31) xor lfsr(LFSR_WIDTH-32));
                busy_rise <= busy_i and not busy_prev;
                falling   <= line_prev and not tx_i;
                line_prev <= tx_i;
                busy_prev <= busy_i;
                done      <= '0';

                if en_i = '0' then
                    armed        <= '0';
                    wait_frame   <= '0';
                    frame_active <= '0';
                    corrupting   <= '0';
                elsif style_i = '1' then
                    -- Continuous: probabilistic per-bit-time corruption.
                    frame_active <= '0';
                    armed        <= '0';
                    if bit_tick = '1' then
                        if lfsr(31 downto 0) < unsigned(rate_i) then
                            corrupting <= '1';
                        else
                            corrupting <= '0';
                        end if;
                    end if;
                else
                    -- Single-shot: arm, then corrupt one bit of the next frame.
                    if trig_i = '1' then
                        armed        <= '1';
                        wait_frame   <= '0';
                        frame_active <= '0';
                        slot_cnt     <= (others => '0');
                        corrupting   <= '0';
                    end if;

                    if armed = '1' and wait_frame = '0' and busy_rise = '1' then
                        wait_frame <= '1';
                    end if;
                    if armed = '1' and wait_frame = '1' and falling = '1' then
                        frame_active <= '1';
                        wait_frame   <= '0';
                        -- The falling edge is the SFD start bit (slot 0).  Counting
                        -- starts at slot 1 (the first data bit) because the start
                        -- bit is never a target and is not counted at its own
                        -- bit-tick; this keeps the byte/bit index exact.
                        slot_cnt     <= to_unsigned(1, 7);
                        target_slot  <= target_cmb;
                    end if;

                    if frame_active = '1' and bit_tick = '1' then
                        if slot_cnt = target_slot then
                            corrupting <= '1';
                        elsif slot_cnt = target_slot + 1 then
                            corrupting   <= '0';
                            done         <= '1';
                            armed        <= '0';
                            frame_active <= '0';
                        end if;
                        slot_cnt <= slot_cnt + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Corrupted line output
    ---------------------------------------------------------------------------
    process (en_i, corrupting, cls_i, tx_i)
    begin
        if en_i = '0' or corrupting = '0' then
            out_o <= tx_i;
        elsif cls_i = '0' then
            out_o <= not tx_i;
        else
            out_o <= '0';
        end if;
    end process;

    done_o <= done;

end architecture rtl;
