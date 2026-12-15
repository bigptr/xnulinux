#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the k27 build VM, emit the T6000 sleep instructions through the first WFI.
set -euo pipefail
cd ~/w/dvm/out/k27/xnu
python3 - <<'PY'
import subprocess
import sys
import tempfile
from pathlib import Path

# Use the committed assembly, since the optional hosted trace patch intercepts this function.
source = subprocess.check_output(["git", "show", "HEAD:osfmk/arm64/machine_routines_asm.s"], text=True)
start = source.index("LEXT(arm64_prepare_for_sleep)")
end = source.index("/*\n * Force WFI to use clock gating only", start)
config = """
#include <pexpert/arm64/board_config.h>
#if !APPLE_ARM64_ARCH_FAMILY || !USE_APPLEARMSMP || !__ARM_GLOBAL_SLEEP_BIT__ || !HAS_RETENTION_STATE || NO_CPU_OVRD || APPLEVIRTUALPLATFORM
#error unexpected T6000 configuration
#endif
"""
text = subprocess.check_output([
    "clang-21", "-E", "-P", "-x", "assembler-with-cpp", "-ffreestanding",
    "-target", "arm64-apple-darwin", "-DKERNEL_PRIVATE", "-DARM64_BOARD_CONFIG_T6000",
    "-Ipexpert", "-Iosfmk", "-",
], input=config + source[start:end], text=True)
# No function prologue or epilogue. Use m1n1's names for the two Apple registers.
start = text.index("PUSH_FRAME") + len("PUSH_FRAME")
end = text.index("\n wfi\n", start)
window = text[start:end].replace("EXEC_END", "").replace("ULL", "")
window = window.replace("CPU_OVRD", "S3_5_C15_C5_0").replace("ACC_OVRD", "S3_5_C15_C6_0")
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run(["as", "-o", "window.o", "-"], input=window + "\nwfi\n",
                   text=True, cwd=tmp, check=True)
    subprocess.run(["objcopy", "-O", "binary", "-j", ".text", "window.o", "window.bin"],
                   cwd=tmp, check=True)
    sys.stdout.buffer.write((Path(tmp) / "window.bin").read_bytes())
PY
