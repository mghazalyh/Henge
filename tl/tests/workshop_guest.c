#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static int counter;
int main(int argc, char **argv) {
    if (argc != 2 || ++counter != 1) return 90;
    printf("workshop %s\n", argv[1]);
    if (!strcmp(argv[1], "exit")) exit(7);
    return !strcmp(argv[1], "second") ? 3 : 0;
}
