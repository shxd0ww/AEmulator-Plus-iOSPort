#include <stdio.h>
#include <unistd.h>

int main(void) {
    printf("vendor-init: stage=userspace\n");
    fflush(stdout);
    for (;;) sleep(3600);
}
