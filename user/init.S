/* Static ring-3 smoke program. int 0x80 uses the kernel's small 64-bit ABI. */
.section .text
.global _start
.type _start, @function
_start:
    test $15, %rsp
    jnz failed
    mov (%rsp), %r12
    cmp $1, %r12
    jb failed
    cmp $2, %r12
    ja failed
    mov 8(%rsp), %rax
    cmpl $0x74696e69, (%rax) /* "init" */
    jne failed
    cmpb $0, 4(%rax)
    jne failed
    cmpq $0, 8(%rsp,%r12,8) /* argv terminator */
    jne failed
    lea 16(%rsp,%r12,8), %r13
    mov (%r13), %rax
    test %rax, %rax
    jz failed
    cmpl $0x4b494255, (%rax) /* "UBIK" */
    jne failed
    cmpw $0x313d, 4(%rax) /* "=1" */
    jne failed
    cmpb $0, 6(%rax)
    jne failed
    cmpq $0, 8(%r13)
    jne failed
    add $16, %r13
    xor %r14d, %r14d
aux_loop:
    mov (%r13), %rax
    test %rax, %rax
    jz aux_done
    cmp $6, %rax
    jne check_entry
    cmpq $4096, 8(%r13)
    jne failed
    or $1, %r14d
check_entry:
    cmp $9, %rax
    jne next_aux
    lea _start(%rip), %rax
    cmp %rax, 8(%r13)
    jne failed
    or $2, %r14d
next_aux:
    add $16, %r13
    jmp aux_loop
aux_done:
    cmp $3, %r14d
    jne failed
    cmp $2, %r12
    jne normal
    mov 16(%rsp), %rax
    cmpb $'w', (%rax)
    je fault_write
    cmpb $'n', (%rax)
    je fault_nx
    cmpb $'k', (%rax)
    je fault_kernel
    cmpb $'i', (%rax)
    je fault_io
    jmp failed
normal:
    call file_tests
    mov $1, %eax
    mov $1, %edi
    lea message(%rip), %rsi
    mov $message_end-message, %edx
    int $0x80
    cmp $message_end-message, %rax
    jne failed
    /* Invalid pointers and unsupported numbers must return, not kill the kernel. */
    mov $1, %eax
    mov $1, %edi
    movabs $0xffffffff80000000, %rsi
    mov $1, %edx
    int $0x80
    cmp $-14, %rax
    jne failed
    mov $999, %eax
    int $0x80
    cmp $-38, %rax
    jne failed
    mov $8, %r14d
user_yield:
    mov $24, %eax
    int $0x80
    test %rax, %rax
    jnz failed
    dec %r14d
    jnz user_yield
    xor %edi, %edi
    jmp exit
fault_write:
    lea _start(%rip), %rax
    movb $0, (%rax)
    jmp failed
fault_nx:
    sub $16, %rsp
    movb $0xc3, (%rsp)
    jmp *%rsp
fault_kernel:
    movabs $0xffffffff80000000, %rax
    mov (%rax), %rax
    jmp failed
fault_io:
    mov $0x10, %eax
    outb %al, $0xf4
failed:
    mov $99, %edi
exit:
    mov $60, %eax
    int $0x80
    ud2
.size _start, .-_start

.type file_tests, @function
file_tests:
    sub $8192, %rsp
    mov %rsp, %rbx
    and $-4096, %rbx
    add $4094, %rbx /* Four-byte reads straddle two reserved stack pages. */

    mov $2, %eax
    lea file_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $3, %rax
    jne failed

    /* A rejected destination must not consume the ELF magic. */
    xor %eax, %eax
    mov $3, %edi
    lea _start(%rip), %rsi
    mov $4, %edx
    int $0x80
    cmp $-14, %rax
    jne failed
    xor %eax, %eax
    mov $3, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $4, %rax
    jne failed
    cmpl $0x464c457f, (%rbx)
    jne failed
    xor %eax, %eax
    mov $3, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $4, %rax
    jne failed
    cmpl $0x00010102, (%rbx) /* ELF64, little endian, version 1, System V. */
    jne failed

    /* Separate opens have independent offsets. */
    mov $2, %eax
    lea file_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $4, %rax
    jne failed
    xor %eax, %eax
    mov $4, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $4, %rax
    jne failed
    cmpl $0x464c457f, (%rbx)
    jne failed
    mov $3, %eax
    mov $4, %edi
    int $0x80
    test %rax, %rax
    jnz failed
    xor %eax, %eax
    mov $4, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $-9, %rax
    jne failed
    mov $3, %eax
    mov $4, %edi
    int $0x80
    cmp $-9, %rax
    jne failed
    mov $3, %eax
    mov $3, %edi
    int $0x80
    test %rax, %rax
    jnz failed
    mov $2, %eax
    lea file_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $3, %rax
    jne failed

    xor %eax, %eax
    mov $3, %edi
    movabs $0xffffffff80000000, %rsi
    xor %edx, %edx
    int $0x80
    test %rax, %rax
    jnz failed
    xor %eax, %eax
    mov $3, %edi
    movabs $0xffffffff80000000, %rsi
    mov $4, %edx
    int $0x80
    cmp $-14, %rax
    jne failed
    xor %eax, %eax
    mov $3, %edi
    mov %rbx, %rsi
    mov $65537, %edx
    int $0x80
    cmp $-22, %rax
    jne failed
    xor %eax, %eax
    mov $35, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $-9, %rax
    jne failed
    mov $3, %eax
    mov $35, %edi
    int $0x80
    cmp $-9, %rax
    jne failed

    /* Serial descriptors are not file slots and cannot be closed. */
    mov $1, %r12d
file_close_serial:
    mov $3, %eax
    mov %r12, %rdi
    int $0x80
    cmp $-9, %rax
    jne failed
    inc %r12d
    cmp $3, %r12d
    jne file_close_serial

    mov $2, %eax
    movabs $0xffffffff80000000, %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $-14, %rax
    jne failed
    mov $1, %r12d
file_readonly_flags:
    mov $2, %eax
    lea file_path(%rip), %rdi
    mov %r12, %rsi
    xor %edx, %edx
    int $0x80
    cmp $-30, %rax
    jne failed
    inc %r12d
    cmp $3, %r12d
    jne file_readonly_flags
    mov $2, %eax
    lea file_path(%rip), %rdi
    mov $0x100, %esi
    xor %edx, %edx
    int $0x80
    cmp $-22, %rax
    jne failed
    mov $2, %eax
    lea missing_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $-2, %rax
    jne failed
    mov $2, %eax
    lea directory_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $-21, %rax
    jne failed

    /* Reopen reset the offset; pointer/length failures must leave it there. */
    xor %eax, %eax
    mov $3, %edi
    mov %rbx, %rsi
    mov $4, %edx
    int $0x80
    cmp $4, %rax
    jne failed
    cmpl $0x464c457f, (%rbx)
    jne failed
    /* Loaded images are at most 16 MiB; allow one extra read for EOF. */
    mov $(16*1024*1024/512+1), %r12d
file_read_to_eof:
    xor %eax, %eax
    mov $3, %edi
    mov %rbx, %rsi
    mov $512, %edx
    int $0x80
    test %rax, %rax
    jz file_fill_slots
    cmp $512, %rax /* Unsigned comparison also rejects negative errors. */
    ja failed
    dec %r12d
    jnz file_read_to_eof
    jmp failed

file_fill_slots:
    mov $4, %r12d
file_open_slot:
    mov $2, %eax
    lea file_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp %r12, %rax
    jne failed
    inc %r12d
    cmp $35, %r12d
    jne file_open_slot
    mov $2, %eax
    lea file_path(%rip), %rdi
    xor %esi, %esi
    xor %edx, %edx
    int $0x80
    cmp $-24, %rax
    jne failed

    /* Leave all 32 slots open so process exit exercises automatic cleanup. */
    mov $1, %eax
    mov $1, %edi
    lea files_message(%rip), %rsi
    mov $files_message_end-files_message, %edx
    int $0x80
    cmp $files_message_end-files_message, %rax
    jne failed
    add $8192, %rsp
    ret
.size file_tests, .-file_tests

.section .rodata
file_path:
    .asciz "/bin/init"
missing_path:
    .asciz "/bin/ubik-file-test-missing"
directory_path:
    .asciz "/"
files_message:
    .ascii "UBIK USER files PASS\n"
files_message_end:
message:
    .ascii "UBIK USER hello\n"
message_end:
.section .note.GNU-stack,"",@progbits
