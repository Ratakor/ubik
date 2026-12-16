/* Linux x86-64 register and stack smoke test, independent of libc. */
.section .text
.global _start
.type _start, @function
_start:
    mov %rsp, %r12
    movabs $0x123456789abcdef0, %rbx
    mov $4096, %r14d
probe_loop:
    mov $39, %eax
    syscall
    test %rax, %rax
    jle failed
    test $15, %r14d
    jnz next_iteration
    mov $24, %eax
    syscall
    test %rax, %rax
    jne failed
next_iteration:
    dec %r14d
    jnz probe_loop
    cmp %r12, %rsp
    jne failed
    movabs $0x123456789abcdef0, %r13
    cmp %r13, %rbx
    jne failed
    mov $1, %eax
    mov $1, %edi
    lea message(%rip), %rsi
    mov $message_end-message, %edx
    syscall
    cmp $message_end-message, %rax
    jne failed
    xor %edi, %edi
    jmp exit
failed:
    mov $91, %edi
exit:
    mov $60, %eax
    syscall
    ud2
.size _start, .-_start
.section .rodata
message:
    .ascii "UBIK LINUX entry PASS\n"
message_end:
.section .note.GNU-stack,"",@progbits
