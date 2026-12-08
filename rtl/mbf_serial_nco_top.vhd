--------------------------------------------------------------------------------
-- mbf_serial_nco_top : KC705 single-wire UART frame link test.
--
-- Structural top level: it only instantiates entities and wires them, with no
-- behavioural processes.  Two uncorrelated ~176.19 MHz clocks (clk_tx, clk_rx) come
-- from the two on-board oscillators via `clocking`; the UART front-end is the
-- single Wishbone master into an `xwb_crossbar` with the Cheby register slaves
-- (mbf_serial_nco_sys_regs / link_tx_regs / link_rx_regs / link_stats_regs /
-- link_gen_regs / ad9744_ctrl_regs / ad9744_stream_gen_regs / board_ctrl_regs).
-- The TX and RX
-- register modules are self-contained: `uart_frame_tx_wrapper` owns the TX register
-- slave + its sys<->clk_tx crossing + the inline loopback `error_inject`, and wraps
-- the always-on datapath child `tune_pll_serial_tx/uart_frame_tx` (the byte
-- serializer); `uart_frame_rx` owns the RX register slave + its clk_rx<->sys crossing
-- + the frame/receiver, so the top only wires the Wishbone interface, the clocks and
-- the UART-frame link.  The link is a single wire that by default runs over the two
-- on-board USER SMA GPIO connectors (`uart_frame_tx_wrapper.tx_o` ->
-- `USER_SMA_GPIO_P`, and `USER_SMA_GPIO_N` -> `uart_frame_rx.rx_i`); the
-- `LOOPBACK` register (system map) selects the internal loopback path
-- (`uart_frame_tx_wrapper.tx_o` -> `uart_frame_rx.rx_i`) instead.  The whole
-- link (byte framing, clock recovery, CRC, sequence/loss tracking) is exercised
-- from the host over the UART register interface.
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.wishbone_pkg.all;
use work.sys_init_pkg.all;
use work.board_config_pkg.all;

library unisim;
use unisim.vcomponents.all;

library colibri;

entity mbf_serial_nco_top is
    generic (
        CLK_FREQ        : integer := 200_000_000;     -- UART host clock (U6, 200 MHz)
        BAUD_RATE       : integer := 115_200;
        -- dac_clk (ADF4351 REFCLK) frequency, used for the AD9744 stream rate
        -- window.  It should match the ADF4351 the host programmes; the FPGA
        -- measures the real value back as DAC_CLK_FREQ, so a mismatch only skews
        -- the reported samples/s (not the data itself).
        DAC_CLK_FREQ_HZ : integer := 210_000_000;
        -- Full-scale frequency of the 48-bit external sine frequency code
        -- (0xFFFFFFFFFFFF -> FREQ_RF Hz) for ad9744_stream_gen.  The default comes
        -- from the generated board_config_pkg (config.yml: freq_rf), so the RTL
        -- frequency mapping always matches the host tools.
        FREQ_RF     : integer := C_FREQ_RF
    );
    port (
        -- 200 MHz differential system clock (U6, AD12/AD11)
        clk_p      : in  std_logic;
        clk_n      : in  std_logic;

        -- 156.25 MHz user clock (Si570, K28/K29) - second oscillator
        user_clk_p : in  std_logic;
        user_clk_n : in  std_logic;

        -- On-board USB-UART (CP2103)
        uart_rx    : in  std_logic;
        uart_tx    : out std_logic;

        -- User SMA GPIO (external single-wire UART-frame link)
        uart_gpio_p : out std_logic;   -- USER_SMA_GPIO_P (J13, Y23): uart_frame_tx.tx_o
        uart_gpio_n : in  std_logic;   -- USER_SMA_GPIO_N (J14, Y24): uart_frame_rx.rx_i

        -- On-board user LEDs
        led        : out std_logic_vector(1 downto 0);

        -- On-board cooling-fan PWM (KC705 J61 SM_FAN_PWM / FPGA pin L26)
        fan_pwm    : out std_logic;

        -- AD9744 mezzanine (FMC HPC): DAC clock + parallel data + ADF4351 SPI
        dac_clk_p  : in  std_logic;                        -- REFCLK_P (FMC CLK0_M2C_P)
        dac_clk_n  : in  std_logic;                        -- REFCLK_N (FMC CLK0_M2C_N)
        dac_data   : out std_logic_vector(13 downto 0);    -- DB13..DB00
        adf_sclk   : out std_logic;                        -- ADF4351_CLK
        adf_data   : out std_logic;                        -- ADF4351_D
        adf_le     : out std_logic;                        -- ADF4351_LE
        adf_ce     : out std_logic                         -- ADF4351_CS
    );
end entity mbf_serial_nco_top;

architecture rtl of mbf_serial_nco_top is
    -- Generated clocks
    signal sys_clk  : std_logic;                 -- 200 MHz (UART / host domain)
    signal clk_tx    : std_logic;                 -- ~176.19 MHz (TX domain, U6)
    signal clk_rx    : std_logic;                 -- ~176.19 MHz (RX domain, U45)
    signal locked_tx : std_logic;
    signal locked_rx : std_logic;

    -- Resets
    signal rst_sys_n : std_logic;                -- power-on reset (sys_clk)
    signal rst_tx_n   : std_logic;                -- MMCM-locked (clk_tx)
    signal rst_rx_n   : std_logic;                -- MMCM-locked (clk_rx)

    -- UART / Wishbone
    signal wb_master_o : t_wishbone_master_out;
    signal wb_master_i : t_wishbone_master_in;

    -- Crossbar (uart_bridge -> 8 register slaves).  The bridge is master 0; the
    -- eight register maps are slaves 0..7 on clean windows:
    --   slave 0 => mbf_serial_nco_sys_regs      (0x00-0x3F,   base 0x00,   mask 0xFFFFFFC0)
    --   slave 1 => link_tx_regs            (0x80-0xBF,   base 0x80,   mask 0xFFFFFFC0)
    --   slave 2 => link_rx_regs            (0x100-0x13F, base 0x100,  mask 0xFFFFFFC0)
    --   slave 3 => link_stats_regs         (0x180-0x1FF, base 0x180,  mask 0xFFFFFF80)
    --   slave 4 => link_gen_regs           (0x200-0x23F, base 0x200,  mask 0xFFFFFFC0)
    --   slave 5 => ad9744_ctrl_regs        (0x240-0x27F, base 0x240,  mask 0xFFFFFFC0)
    --   slave 6 => ad9744_stream_gen_regs  (0x280-0x2FF, base 0x280,  mask 0xFFFFFF80)
    --   slave 7 => board_ctrl_regs         (0x300-0x33F, base 0x300,  mask 0xFFFFFFC0)
    constant c_xbar_address : t_wishbone_address_array(7 downto 0) := (
        0 => x"00000000", 1 => x"00000080", 2 => x"00000100", 3 => x"00000180",
        4 => x"00000200", 5 => x"00000240", 6 => x"00000280", 7 => x"00000300");
    constant c_xbar_mask : t_wishbone_address_array(7 downto 0) := (
        0 => x"FFFFFFC0", 1 => x"FFFFFFC0", 2 => x"FFFFFFC0", 3 => x"FFFFFF80",
        4 => x"FFFFFFC0", 5 => x"FFFFFFC0", 6 => x"FFFFFF80", 7 => x"FFFFFFC0");

    signal wb_slave_in      : t_wishbone_slave_in_array(0 downto 0);
    signal wb_slave_out     : t_wishbone_slave_out_array(0 downto 0);
    signal wb_slave_i_arr   : t_wishbone_master_in_array(7 downto 0);
    signal wb_slave_o_arr   : t_wishbone_master_out_array(7 downto 0);

    -- One-shot init Wishbone master + boot mux.  The init owns the single
    -- crossbar master until it is done (init only runs at power-up), then the
    -- UART host takes over.  No crossbar arbitration is needed.
    signal init_wb_o        : t_wishbone_master_out;
    signal init_wb_i        : t_wishbone_master_in;
    signal init_done        : std_logic;
    signal sel_init         : std_logic;

    -- Boot-time init sequence: program the ADF4351 to the nominal 210 MHz DAC
    -- clock (R5 -> R0, aux RF output enabled via R4 DB8=1 so the FPGA sees
    -- dac_clk on FMC CLK0_M2C) and apply the KC705 clock/data alignment
    -- (rising edge, IDELAY tap 31).  Absolute byte addresses, matching the
    -- software/host/tools/adf4351.yml values and the register table in doc/register-map.md.
    constant c_init_writes : t_wb_write_array := (
        (x"00000258", x"00400005"),  -- SPI_DATA R5
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000258", x"00CC816C"),  -- SPI_DATA R4 (aux on, /16)
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000258", x"00000643"),  -- SPI_DATA R3
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000258", x"00004E42"),  -- SPI_DATA R2
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000258", x"00000011"),  -- SPI_DATA R1
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000258", x"00A80000"),  -- SPI_DATA R0
        (x"0000025C", x"00000001"),  -- SPI_GO
        (x"00000270", x"00000000"),  -- DAC_DATA_EDGE = rising
        (x"00000268", x"0000001F"),  -- DAC_CLK_DELAY = tap 31 (31/31)
        (x"0000026C", x"00000001")   -- DAC_CLK_DELAY_LD (load tap)
    );

    -- Frame-received activity pulse (sys_clk) from the RX module.
    signal rx_valid_in : std_logic;

    -- TX data plane : signal_gen (clk_tx) -> uart_frame_tx_wrapper (always-ready)
    signal gen_data_tx       : std_logic_vector(47 downto 0);  -- 48-bit sample (clk_tx)
    signal gen_data_valid_tx : std_logic;                      -- clk_tx send pulse
    signal tx_ready_tx       : std_logic;                      -- clk_tx transmitter ready (always 1)

    -- RX data plane (uart_frame_rx -> link_stats + DAC frequency); bit47 = rx_data_hi_in(15)
    signal rx_data_lo_in : std_logic_vector(31 downto 0);
    signal rx_data_hi_in : std_logic_vector(15 downto 0);

    -- Reassembled 48-bit RX payload (bit47 = rx_data_hi_in(15)).  It feeds the
    -- received-data statistics (link_stats.data_i) and, when FREQ_SEL.sel = 1
    -- (the reset default), drives the AD9744 sine frequency as freq_ext_rx.  As a
    -- frequency code it is unsigned (linear 0..0xFFFFFFFFFFFF -> 0..FREQ_RF Hz);
    -- large codes alias to a mirror/wrapped tone by design.
    signal freq_ext_rx : std_logic_vector(47 downto 0);

    -- UART-frame single-wire link.  `uart_serial_tx` is the clk_tx serial line out of
    -- the TX module (carried by the error injector, so it is clean or corrupted
    -- accordingly); it always drives the USER_SMA_GPIO_P output and, when the
    -- internal-loopback register is set, also feeds the RX.  `uart_serial_rx` is the
    -- line into the RX module: the internal loopback (tx_o) when LOOPBACK.loopback=1,
    -- else the external USER_SMA_GPIO_N input.  `loopback_sel` is the sys_clk
    -- register bit (reset 0 = external SMA link).
    signal uart_serial_tx : std_logic;
    signal uart_serial_rx : std_logic;
    signal loopback_sel   : std_logic;

    -- ADC/DAC clock (ADF4351 REFCLK -> FMC CLK0_M2C -> IBUFDS -> IDELAYE2 -> BUFG)
    signal dac_clk_raw     : std_logic;                 -- IBUFDS output
    signal dac_clk_delayed : std_logic;                 -- IDELAYE2 output -> BUFG
    signal dac_clk         : std_logic;                 -- BUFG output (domain clock)
    signal dac_rst_n       : std_logic;

    -- Tunable IDELAY tap (sys_clk, driven from ad9744_ctrl DAC_CLK_DELAY regs)
    signal dac_delay_tap : std_logic_vector(4 downto 0);
    signal dac_delay_ld  : std_logic;

    -- ADC/DAC dac_clk data stream (ad9744_stream_gen -> ad9744_ctrl; valid-only)
    signal adc_stream_data  : std_logic_vector(47 downto 0);
    signal adc_stream_valid : std_logic;
begin

    ---------------------------------------------------------------------------
    -- Clocks
    ---------------------------------------------------------------------------
    i_clk : entity work.clocking
        generic map (
            G_CLKIN_PERIOD_TX => 5.000,      -- 200 MHz -> ~176.19 MHz
            G_MULT_TX         => 37.0,
            G_DIV_TX          => 6,
            G_OUT0_DIV_TX     => 7,
            G_CLKIN_PERIOD_RX => 6.400,      -- 156.25 MHz -> ~176.19 MHz
            G_MULT_RX         => 54.125,
            G_DIV_RX          => 8,
            G_OUT0_DIV_RX     => 6
        )
        port map (
            clk_p      => clk_p,
            clk_n      => clk_n,
            user_clk_p => user_clk_p,
            user_clk_n => user_clk_n,
            sys_clk    => sys_clk,
            clk_tx      => clk_tx,
            clk_rx      => clk_rx,
            locked_tx   => locked_tx,
            locked_rx   => locked_rx
        );

    ---------------------------------------------------------------------------
    -- Resets (sys power-on; the two ~176.19 MHz domains use their MMCM lock)
    ---------------------------------------------------------------------------
    i_reset : entity work.power_on_reset
        port map (
            clk_i   => sys_clk,
            rst_n_o => rst_sys_n
        );

    rst_tx_n <= locked_tx;
    rst_rx_n <= locked_rx;

    ---------------------------------------------------------------------------
    -- ADC/DAC clock : ADF4351 REFCLK from the mezzanine (differential LVDS clock
    -- input on FMC CLK0_M2C) -> IBUFDS -> IDELAYE2 -> BUFG -> dac_clk.  This is a
    -- *fourth*, asynchronous clock domain (separate set_clock_groups group in the
    -- XDC).  The IDELAYE2 is a host-tunable delay (DAC_CLK_DELAY / 
    -- DAC_CLK_DELAY_LD in ad9744_ctrl, 0..31 taps x ~78 ps) that phase-shifts the
    -- whole dac_clk domain -- and therefore the launch phase of the AD9744 DB
    -- output bus -- so the data can be aligned into the DAC's CLK setup/hold
    -- window at high sample rates (source-synchronous timing).
    ---------------------------------------------------------------------------
    i_bufds_dac : IBUFDS
        port map (I => dac_clk_p, IB => dac_clk_n, O => dac_clk_raw);

    i_idelay_dac : IDELAYE2
        generic map (
            DELAY_SRC             => "IDATAIN",
            HIGH_PERFORMANCE_MODE => "TRUE",
            IDELAY_TYPE           => "VAR_LOAD",
            IDELAY_VALUE          => 0,
            REFCLK_FREQUENCY      => 200.0,
            SIGNAL_PATTERN        => "CLOCK"
        )
        port map (
            C            => sys_clk,
            CE           => '0',
            CINVCTRL     => '0',
            CNTVALUEIN   => dac_delay_tap,
            CNTVALUEOUT  => open,
            DATAIN       => '0',
            DATAOUT      => dac_clk_delayed,
            IDATAIN      => dac_clk_raw,
            INC          => '0',
            LD           => dac_delay_ld,
            LDPIPEEN     => '0',
            REGRST       => '0'
        );

    -- Reference clock for the IDELAY calibration (one IDELAYCTRL per IO bank).
    i_idelayctrl_dac : IDELAYCTRL
        port map (
            RST    => not rst_sys_n,
            REFCLK => sys_clk,
            RDY    => open
        );

    i_bufg_dac : BUFG
        port map (I => dac_clk_delayed, O => dac_clk);

    -- DAC-clock-domain reset: synchronize the sys reset into dac_clk (it is async
    -- to sys_clk, so this path is handled by the reset synchronizing chain and, in
    -- any case, cut by the clock groups).
    i_dac_rst_sync : entity colibri.synchro_reset
        generic map (
            g_IN_POLARITY  => '1',
            g_OUT_POLARITY => '0',
            g_DURATION     => 1
        )
        port map (
            clk_i   => dac_clk,
            reset_i => not rst_sys_n,
            reset_o => dac_rst_n
        );

    ---------------------------------------------------------------------------
    -- UART bridge (general-cores UART + register protocol) -> register slaves
    ---------------------------------------------------------------------------
    i_uart : entity work.uart_bridge
        generic map (
            CLK_FREQ  => CLK_FREQ,
            BAUD_RATE => BAUD_RATE
        )
        port map (
            clk_i      => sys_clk,
            rst_n_i    => rst_sys_n,
            uart_rx_i  => uart_rx,
            uart_tx_o  => uart_tx,
            wb_out     => wb_master_o,
            wb_in      => wb_master_i,
            rx_valid_o => open,
            tx_busy_o  => open
        );

    ---------------------------------------------------------------------------
    -- One-shot boot init (Wishbone master).  It configures the ADF4351 DAC
    -- clock and the dac_clk/data alignment at power-up, then hands the bus back
    -- to the UART host.  Because it only runs once at boot, the single
    -- crossbar master is simply muxed between the init and the UART bridge
    -- (init owns the bus until `done`, then the UART takes over) - no crossbar
    -- arbitration needed.
    ---------------------------------------------------------------------------
    i_init : entity work.sys_init
        generic map (
            G_START_DELAY => 2000,
            G_WRITE_GAP   => 2000,
            G_WRITES      => c_init_writes
        )
        port map (
            clk_i       => sys_clk,
            rst_n_i     => rst_sys_n,
            en_i        => '1',
            wb_master_o => init_wb_o,
            wb_master_i => init_wb_i,
            busy_o      => open,
            done_o      => init_done
        );

    ---------------------------------------------------------------------------
    -- Wishbone crossbar : the single UART master into the eight register slaves.
    -- The init is master only during boot (muxed in front of the crossbar), so
    -- `g_num_masters` stays 1.
    ---------------------------------------------------------------------------
    sel_init <= not init_done;
    wb_slave_in(0) <= init_wb_o when sel_init = '1' else wb_master_o;
    init_wb_i      <= wb_slave_out(0);
    wb_master_i    <= wb_slave_out(0);

    i_crossbar : entity work.xwb_crossbar
        generic map (
            g_num_masters => 1,
            g_num_slaves  => 8,
            g_registered  => false,
            g_address     => c_xbar_address,
            g_mask        => c_xbar_mask
        )
        port map (
            clk_sys_i => sys_clk,
            rst_n_i   => rst_sys_n,
            slave_i   => wb_slave_in,
            slave_o   => wb_slave_out,
            master_i  => wb_slave_i_arr,
            master_o  => wb_slave_o_arr,
            sdb_sel_o => open
        );

    ---------------------------------------------------------------------------
    -- System register slave (IDENT / VERSION / GIT_REV / GIT_DIRTY / LOOPBACK).
    ---------------------------------------------------------------------------
    i_sys_regs : entity work.mbf_serial_nco_sys_regs_wrapper
        port map (
            clk_i        => sys_clk,
            rst_n_i      => rst_sys_n,
            wb_i         => wb_slave_o_arr(0),
            wb_o         => wb_slave_i_arr(0),
            loopback_o   => loopback_sel
        );

    ---------------------------------------------------------------------------
    -- Signal generator (self-contained): owns its register map + its clk_tx
    -- waveform datapath, and feeds uart_frame_tx over the clk_tx data plane.  It
    -- replaces the old host-payload (TX_DATA/SEND_GO) path.
    ---------------------------------------------------------------------------
    i_gen : entity work.signal_gen
        generic map (
            DATA_WIDTH   => 48,
            PHASE_WIDTH  => 32,
            CORDIC_WIDTH => 32,
            CORDIC_ITERS => 24
        )
        port map (
            clk_sys_i     => sys_clk,
            rst_sys_n_i   => rst_sys_n,
            wb_i          => wb_slave_o_arr(4),
            wb_o          => wb_slave_i_arr(4),

            clk_tx_i       => clk_tx,
            rst_tx_n_i     => rst_tx_n,

            data_o        => gen_data_tx,
            data_valid_o  => gen_data_valid_tx,
            tx_ready_i    => tx_ready_tx
        );

    ---------------------------------------------------------------------------
    -- Transmitter register module (self-contained): writes the TX register slave,
    -- crosses to clk_tx and wraps the always-on datapath child.  It exposes the
    -- clk_tx-domain controls/status for the loopback error injector.
    ---------------------------------------------------------------------------
    i_tx : entity work.uart_frame_tx_wrapper
        generic map (
            DATA_WIDTH => 48,
            CRC_WIDTH  => 16,
            BAUD_WIDTH => 17,
            SFD        => x"7E"
        )
        port map (
            clk_sys_i      => sys_clk,
            rst_sys_n_i    => rst_sys_n,
            wb_i           => wb_slave_o_arr(1),
            wb_o           => wb_slave_i_arr(1),

            clk_tx_i        => clk_tx,
            rst_tx_n_i      => rst_tx_n,

            -- clk_tx data plane (from the signal generator)
            data_i        => gen_data_tx,
            data_valid_i  => gen_data_valid_tx,
            tx_ready_o    => tx_ready_tx,

            tx_o           => uart_serial_tx
        );

    ---------------------------------------------------------------------------
    -- UART-frame link routing (sys_clk select, combinational).  The TX serial line
    -- always drives the external USER_SMA_GPIO_P output; the RX input is either the
    -- internal loopback (tx_o, when LOOPBACK.loopback = 1) or the external
    -- USER_SMA_GPIO_N input (the reset-default external link).  This is the same
    -- single-wire path the original internal loopback used, so no CDC/XDC change is
    -- needed - the RX front-end treats the muxed line as an asynchronous UART input.
    ---------------------------------------------------------------------------
    uart_gpio_p    <= uart_serial_tx;
    uart_serial_rx <= uart_serial_tx when loopback_sel = '1' else uart_gpio_n;

    ---------------------------------------------------------------------------
    -- Receiver register module (self-contained): recovers/decodes the frame in
    -- clk_rx from `rx_i` (internal loopback or the external USER_SMA_GPIO_N line).
    -- It writes the RX register slave and manages the sequence automatically
    -- (RX_SEQ / LOST_CNT).
    ---------------------------------------------------------------------------
    i_rx : entity work.uart_frame_rx
        generic map (
            DATA_WIDTH => 48,
            CRC_WIDTH  => 16,
            BAUD_WIDTH => 17,
            SFD        => x"7E"
        )
        port map (
            clk_sys_i      => sys_clk,
            rst_sys_n_i    => rst_sys_n,
            wb_i           => wb_slave_o_arr(2),
            wb_o           => wb_slave_i_arr(2),

            clk_rx_i        => clk_rx,
            rst_rx_n_i      => rst_rx_n,

            rx_i           => uart_serial_rx,

            rx_valid_o     => rx_valid_in,
            data_lo_o      => rx_data_lo_in,
            data_hi_o      => rx_data_hi_in
        );

    ---------------------------------------------------------------------------
    -- Received-data statistics (link_stats) : passively observes the RX data
    -- plane (48-bit signed payload + one-cycle valid pulse, both sys_clk).  The
    -- only connections from uart_frame_rx are `data_hi_o`/`data_lo_o` and
    -- `rx_valid_o` -- there is no other link between the two modules.  The same
    -- reassembled payload (freq_ext_rx) also drives the AD9744 sine frequency
    -- when FREQ_SEL.sel = 1 (see the stream-gen instantiation below).
    ---------------------------------------------------------------------------
    freq_ext_rx <= rx_data_hi_in & rx_data_lo_in;   -- 48-bit RX payload (bit47 = hi(15))

    i_stats : entity work.link_stats
        generic map (
            DATA_WIDTH  => 48,
            CLK_FREQ_HZ => CLK_FREQ
        )
        port map (
            clk_sys_i      => sys_clk,
            rst_sys_n_i    => rst_sys_n,
            wb_i           => wb_slave_o_arr(3),
            wb_o           => wb_slave_i_arr(3),

            data_i         => freq_ext_rx,
            data_valid_i   => rx_valid_in
        );

    ---------------------------------------------------------------------------
    -- AD9744 stream-data generator (dac_clk): the sample source for the DAC.
    -- Its register map is in sys_clk; the waveform datapath runs in dac_clk, so
    -- the stream can run up to the AD9744 conversion clock (dac_clk), with the
    -- config crossed sys_clk -> dac_clk and `streaming` crossed back.
    ---------------------------------------------------------------------------
    i_adc_gen : entity work.ad9744_stream_gen
        generic map (
            DATA_WIDTH      => 48,
            PHASE_WIDTH     => 48,
            CORDIC_WIDTH    => 32,
            CORDIC_ITERS    => 24,
            DAC_CLK_FREQ_HZ => DAC_CLK_FREQ_HZ,
            FREQ_RF     => FREQ_RF
        )
        port map (
            clk_sys_i      => sys_clk,
            rst_sys_n_i    => rst_sys_n,
            wb_i           => wb_slave_o_arr(6),
            wb_o           => wb_slave_i_arr(6),

            -- External 48-bit frequency code: driven by the received RX payload
            -- (freq_ext_rx, the last frame's 48-bit value), used when FREQ_SEL.sel
            -- = 1 (the reset default).  It is an unsigned code, linear (0 -> 0 Hz,
            -- 0xFFFFFFFFFFFF -> FREQ_RF Hz); a code pushing f above the dac_clk
            -- Nyquist aliases to a mirror/wrapped tone by design.
            freq_ext_i     => freq_ext_rx,

            clk_dac_i      => dac_clk,
            rst_dac_n_i    => dac_rst_n,

            data_o         => adc_stream_data,
            data_valid_o   => adc_stream_valid
        );

    ---------------------------------------------------------------------------
    -- AD9744 controller (self-contained): consumes the dac_clk stream (now the
    -- same domain as the generator, so no CDC FIFO), drives the 14-bit DAC bus,
    -- reports data rate / mean, programs the ADF4351 over SPI and measures
    -- dac_clk.
    ---------------------------------------------------------------------------
    i_adc_ctrl : entity work.ad9744_ctrl
        generic map (
            DAC_CLK_FREQ_HZ => DAC_CLK_FREQ_HZ,
            DAC_REF_FREQ_HZ => CLK_FREQ,
            SPI_WIDTH       => 32,
            SPI_DIV         => 10      -- SCLK = sys_clk/20 = 10 MHz (ADF4351 SPI timing)
        )
        port map (
            clk_sys_i      => sys_clk,
            rst_sys_n_i    => rst_sys_n,
            wb_i           => wb_slave_o_arr(5),
            wb_o           => wb_slave_i_arr(5),

            src_data_i     => adc_stream_data(31 downto 18),  -- [31:18] window of the 48-bit generator sample (CORDIC y + DC)
            src_valid_i    => adc_stream_valid,

            dac_clk_i      => dac_clk,
            dac_rst_n_i    => dac_rst_n,

            dac_data_o     => dac_data,

            adf_sclk_o     => adf_sclk,
            adf_data_o     => adf_data,
            adf_le_o       => adf_le,
            adf_ce_o       => adf_ce,

            dac_clk_delay_o    => dac_delay_tap,
            dac_clk_delay_ld_o => dac_delay_ld
        );

    ---------------------------------------------------------------------------
    -- On-board control (fan PWM + user LEDs + measured clock frequencies):
    -- self-contained sys_clk module.  Its Wishbone slave is crossbar slave 7
    -- (0x300); it drives the cooling-fan PWM (pin L26), the two user LEDs and
    -- reports the clk_tx / clk_rx frequencies measured against sys_clk.
    ---------------------------------------------------------------------------
    i_fan_led : entity work.board_ctrl
        port map (
            clk_sys_i   => sys_clk,
            rst_sys_n_i => rst_sys_n,
            wb_i        => wb_slave_o_arr(7),
            wb_o        => wb_slave_i_arr(7),

            activity_i  => rx_valid_in,
            clk_tx_i    => clk_tx,
            clk_rx_i    => clk_rx,
            fan_pwm_o   => fan_pwm,
            led_o       => led
        );

end architecture rtl;
