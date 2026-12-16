#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int copy(int fd)
{
    char buffer[4096];
    for (;;) {
        ssize_t count = read(fd, buffer, sizeof(buffer));
        if (count < 0) {
            if (errno == EINTR)
                continue;
            perror("cat: read");
            return 1;
        }
        if (count == 0)
            return 0;
        for (ssize_t offset = 0; offset < count;) {
            ssize_t written = write(STDOUT_FILENO, buffer + offset, (size_t)(count - offset));
            if (written < 0 && errno == EINTR)
                continue;
            if (written <= 0) {
                if (written == 0)
                    errno = EIO;
                perror("cat: write");
                return 1;
            }
            offset += written;
        }
    }
}

int main(int argc, char **argv)
{
    if (argc == 1)
        return copy(STDIN_FILENO);

    int status = 0;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "-") == 0) {
            status |= copy(STDIN_FILENO);
            continue;
        }
        int fd;
        do {
            fd = open(argv[i], O_RDONLY);
        } while (fd < 0 && errno == EINTR);
        if (fd < 0) {
            perror(argv[i]);
            status = 1;
            continue;
        }
        status |= copy(fd);
        if (close(fd) < 0) {
            perror("cat: close");
            status = 1;
        }
    }
    return status;
}
