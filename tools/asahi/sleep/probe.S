// SPDX-License-Identifier: GPL-2.0-only
// TCG-only virt guest. Synthetic x20=CYC_OVRD, x21=ACC_OVRD.
// Only the register fragments selected by replay.py may run here.
.global _start
_start:
    msr daifset, #15
    msr spsel, #1
    ldr x18, =0x41000000       // scratch stack in virt RAM
    mov sp, x18
    mov x22, #0x09000000       // virt PL011
    adr x18, vectors
    msr vbar_el1, x18
    isb
    ldr x20, =CYC
    ldr x21, =ACC
    mov x0, #DEEP
    mov x2, #1                 // m1n1 apple_sysregs_unlocked
    b fragment + ENTRY
    .ltorg
    .balign 2048
vectors:
    .space 512                 // current EL, SP_EL1, synchronous exception
    b trap
    .space 1532
trap:
    // Unknown system register. ELR_EL1 still identifies the instruction.
    mrs x23, elr_el1
    ldr w24, [x23]
    sub sp, sp, #96
    stp x0, x1, [sp]
    stp x8, x9, [sp, #64]
    and w25, w24, #31          // Only x0, x1, x9 occur as Rt in the fragments.
    cmp w25, #1
    b.ls 1f
    cmp w25, #9
    b.ne fail
1:
    bic w26, w24, #31
    bic w26, w26, #(1<<21)     // MRS has bit 21 set, MSR has it clear.
    ldr w27, =0xd51df500
    cmp w26, w27
    b.eq cyc
    ldr w27, =0xd51df600
    cmp w26, w27
    b.ne fail
    tbnz w24, #21, read_acc
    ldr x21, [sp, x25, lsl #3]
read_acc:
    mov x26, x21
    b event
cyc:
    tbnz w24, #21, read_cyc
    ldr x20, [sp, x25, lsl #3]
read_cyc:
    mov x26, x20
event:
    str x26, [sp, x25, lsl #3]
    ldp x0, x1, [sp]
    ldp x8, x9, [sp, #64]
    add sp, sp, #96
    // UART record = offset, opcode, value (little endian).
    adr x28, fragment
    sub w28, w23, w28
    orr x28, x28, x24, lsl #32
    bl send
    mov x28, x26
    bl send
    add x23, x23, #4
    msr elr_el1, x23
    eret
send:
    mov x29, #8
2:
    strb w28, [x22]
    lsr x28, x28, #8
    subs x29, x29, #1
    b.ne 2b
    ret
fail:
    mov x28, #-1               // partial record, rejected by decode()
    bl send
done:
    ldr x28, =0x454e4f44
    bl send
    ldr w0, =0x84000008        // PSCI SYSTEM_OFF for this TCG guest
    hvc #0
    b .
    .ltorg
fragment:
