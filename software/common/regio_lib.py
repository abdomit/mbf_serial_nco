#!/usr/bin/env python3
"""Shared register-access core for the mbf_serial_nco FPGA.

This is the *single* home for the UART register protocol and the command
helpers used by regio_cli.py (UART CLI), regio_server.py (TCP service) and
regio_client.py (TCP client).  It only knows raw 16-bit byte addresses and
32-bit values -- no register-map knowledge -- so it stays stable across
register-map changes.  It is the code installed on/around the Raspberry Pi;
bump VERSION on every change, however minor.

Wire protocol (see rtl/uart_reg_bridge.vhd), big-endian data.  The address is
2 bytes (high byte first) so the crossbar can route the 0x100 region (bit 8)
in addition to the four 0x00-0xFF regions:
    Read   command: [0x5A][0x02][ADDR_H][ADDR_L]
                    -> reply [0x5A][0x02][ADDR_H][ADDR_L][STATUS][D31..D0] (9 bytes)
    Write  command: [0x5A][0x01][ADDR_H][ADDR_L][D31..D0]
                    -> reply [0x5A][0x01][ADDR_H][ADDR_L][STATUS]        (5 bytes)
STATUS 0x00 = OK, 0x01 = bus error.
"""

# --------------------------------------------------------------------------- #
# Version.  Bump this on EVERY change to this file, however minor.  It is the
# contract remote scripts rely on to detect a different deployed tool.
# --------------------------------------------------------------------------- #
VERSION = "2.0.0"

# Defaults (override with -p/-b/-t, or --uart/--baud/--timeout on the server,
# or the REG_IO_PORT environment variable).
DEFAULT_PORT = "/dev/ttyUSB1"
DEFAULT_BAUD = 115200
DEFAULT_TIMEOUT = 1.0

# --------------------------------------------------------------------------- #
# Protocol constants (frozen; see rtl/uart_reg_bridge.vhd).
# --------------------------------------------------------------------------- #
SOP = 0x5A
CMD_WRITE = 0x01
CMD_READ = 0x02
STATUS_OK = 0x00
READ_REPLY_LEN = 9
WRITE_REPLY_LEN = 5


class RegClient:
    """A UART <-> Wishbone <-> regmap client, one transaction at a time.

    Takes/returns plain integers (address 0..0xFFFF, value 0..0xFFFFFFFF); no
    register-map knowledge here.
    """

    def __init__(self, port, baud=DEFAULT_BAUD, timeout=DEFAULT_TIMEOUT):
        try:
            import serial
        except ImportError as exc:  # pragma: no cover
            raise RuntimeError("pyserial is required: pip install pyserial") from exc
        self._ser = serial.Serial(port, baud, timeout=timeout,
                                  bytesize=8, parity="N", stopbits=1)

    def _read_exact(self, n):
        data = b""
        while len(data) < n:
            chunk = self._ser.read(n - len(data))
            if not chunk:
                break
            data += chunk
        return data

    def read(self, address):
        addr = address & 0xFFFF
        self._ser.reset_input_buffer()
        self._ser.write(bytes([SOP, CMD_READ, (addr >> 8) & 0xFF, addr & 0xFF]))
        resp = self._read_exact(READ_REPLY_LEN)
        if len(resp) < READ_REPLY_LEN:
            raise RuntimeError(
                f"short read reply ({len(resp)} bytes): {resp.hex() or '(empty)'}")
        if (resp[0] != SOP or resp[1] != CMD_READ
                or resp[2] != (addr >> 8) & 0xFF or resp[3] != addr & 0xFF):
            raise RuntimeError(f"bad read reply header: {resp.hex()}")
        if resp[4] != STATUS_OK:
            raise RuntimeError(f"read bus error (status=0x{resp[4]:02x})")
        return int.from_bytes(resp[5:9], "big")

    def write(self, address, value):
        addr = address & 0xFFFF
        data = bytes([SOP, CMD_WRITE, (addr >> 8) & 0xFF, addr & 0xFF,
                      (value >> 24) & 0xFF, (value >> 16) & 0xFF,
                      (value >> 8) & 0xFF, value & 0xFF])
        self._ser.reset_input_buffer()
        self._ser.write(data)
        resp = self._read_exact(WRITE_REPLY_LEN)
        if len(resp) < WRITE_REPLY_LEN:
            raise RuntimeError(
                f"short write reply ({len(resp)} bytes): {resp.hex() or '(empty)'}")
        if (resp[0] != SOP or resp[1] != CMD_WRITE
                or resp[2] != (addr >> 8) & 0xFF or resp[3] != addr & 0xFF):
            raise RuntimeError(f"bad write reply header: {resp.hex()}")
        if resp[4] != STATUS_OK:
            raise RuntimeError(f"write bus error (status=0x{resp[4]:02x})")

    def version(self):
        """Report this module's version (the deployed UART core)."""
        return VERSION

    def close(self):
        self._ser.close()


def parse_addr(text):
    """Parse a byte address ('0x08', '8') -> int 0..0xFFFF."""
    try:
        value = int(text, 0)
    except ValueError:
        raise ValueError(f"invalid address: {text!r}")
    if not (0 <= value <= 0xFFFF):
        raise ValueError(f"address out of range 0x0000..0xFFFF: {text!r}")
    return value


def parse_value(text):
    """Parse a 32-bit value ('0x3', '3') -> int 0..0xFFFFFFFF."""
    try:
        value = int(text, 0)
    except ValueError:
        raise ValueError(f"invalid value: {text!r}")
    if not (0 <= value <= 0xFFFFFFFF):
        raise ValueError(f"value out of range 0x00000000..0xFFFFFFFF: {text!r}")
    return value


def format_value(value):
    return f"0x{value:08x}"


def dispatch(client, tokens):
    """Run one parsed command and return its output line on success.

    `client` is anything with a .read(addr)->int, .write(addr,value) and
    .version()->str interface (RegClient or TcpClient).
    """
    if not tokens:
        raise ValueError("empty command")
    cmd = tokens[0]
    if cmd == "read":
        if len(tokens) != 2:
            raise ValueError("usage: read <addr>")
        return format_value(client.read(parse_addr(tokens[1])))
    if cmd == "write":
        if len(tokens) != 3:
            raise ValueError("usage: write <addr> <value>")
        client.write(parse_addr(tokens[1]), parse_value(tokens[2]))
        return "OK"
    if cmd == "version":
        if len(tokens) != 1:
            raise ValueError("usage: version")
        return client.version()
    raise ValueError(f"unknown command: {cmd!r} (expected 'read', 'write' or 'version')")


def handle_command(client, text):
    """Parse one command line and return its response (never raises).

    Returns None for blank/comment lines (no response expected) and
    'ERR <message>' on failure.
    """
    line = text.strip()
    if not line or line.startswith("#"):
        return None
    try:
        return dispatch(client, line.split())
    except Exception as exc:
        return f"ERR {exc}"


def run_batch(client, lines, out=None):
    """Process a stream of commands; one output line each. Returns exit code."""
    if out is None:
        import sys
        out = sys.stdout
    failed = False
    for line in lines:
        result = handle_command(client, line)
        if result is None:
            continue
        if result.startswith("ERR"):
            failed = True
        print(result, file=out)
        out.flush()
    return 1 if failed else 0
