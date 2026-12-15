#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
. "$(dirname "$0")/lib.sh"
V=$HOME/xnuvm
mkdir -p "$V"
: > "$V/mac.img"
export CPUSET=2-7
stub taskset <<'EOF'
printf '%s\n' "$@" > "$T/args"
printf '%s\n' "${TMPDIR:-}" > "$T/tmpdir"
echo "$$" > "$HOME/xnuvm/qemu.pid"
EOF

launch() { bash "$REPO/tools/asahi/guest/run-vm.sh" "$@" > "$T/out" 2>&1; }
arg() { grep -Fxq -- "$1" "$T/args"; }
check 'normal launch' launch
check 'direct I/O on the persistent Ubuntu disk' arg "if=none,id=d0,file=$V/disk.img,format=raw,cache=none,aio=native,discard=unmap"
check 'normal networking' arg 'user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22'
check 'persistent by default' not arg -snapshot
check 'no QEMU debug log by default' not arg -D
mv "$V/qemu.pid" "$T/persistent.pid"
check 'snapshot launch' launch --snapshot
check 'all writable drives use temporary overlays' arg -snapshot
check 'overlays on the VM filesystem' grep -Fxq "$V" "$T/tmpdir"
check 'buffered Ubuntu disk for the overlay' arg "if=none,id=d0,file=$V/disk.img,format=raw,discard=unmap"
check 'hosted macOS disk attached' arg "if=none,id=mac,file=$V/mac.img,format=raw,discard=unmap"
check 'restricted network with local SSH' arg 'user,restrict=on,id=n0,hostfwd=tcp:127.0.0.1:2222-:22'
check 'guest error diagnostics' arg guest_errors,unimp
check 'log outside the overlay' arg "$V/qemu-snapshot.log"
mv "$V/qemu.pid" "$T/snapshot.pid"
check 'reject misspelled mode' not launch --snap
check 'reject extra arguments' not launch --snapshot unexpected
finish
