#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static _Thread_local volatile int tls_value = 7;

int main(void)
{
    if (tls_value != 7)
        return 80;
    tls_value = 19;
    if (tls_value != 19)
        return 81;
    if (getpid() <= 0)
        return 82;

    unsigned char *allocation = malloc(8192);
    if (allocation == NULL)
        return 83;
    volatile unsigned char *bytes = allocation;
    for (size_t i = 0; i < 8192; ++i)
        bytes[i] = (unsigned char)(i * 37u + 11u);
    for (size_t i = 0; i < 8192; ++i) {
        if (bytes[i] != (unsigned char)(i * 37u + 11u)) {
            free(allocation);
            return 84;
        }
    }
    free(allocation);
    if (puts("UBIK LINUX musl hello") == EOF)
        return 85;
    return 0;
}
