# Top synthesis manifest for the Xilinx KC705 demo board (hdlmake).
#
# Usage (from this directory):
#     hdlmake          # generates the synthesis Makefile
#     make             # runs Vivado in batch: project -> synthesize -> ... -> bitstream
#
# If hdlmake cannot resolve the VHDL hierarchy, use `hdlmake -a makefile`
# (the `-a` flag adds all listed files instead of relying on the parser).
target = "xilinx"
action = "synthesis"

syn_tool    = "vivado"
syn_device  = "xc7k325t"
syn_package = "ffg900"
syn_grade   = "-2"
syn_top     = "mbf_serial_nco_top"
syn_project = "mbf_serial_nco"
language    = "vhdl"

files = [
    "../../constraints/kc705.xdc",
]

modules = {
    "local": [
        "../../rtl/",
        "../../ip-cores/general-cores/",
        "../../rtl/colibri/",
    ],
}
