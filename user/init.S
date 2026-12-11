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
.section .rodata
message:
    .ascii "UBIK USER hello\n"
message_end:
.section .note.GNU-stack,"",@progbits
