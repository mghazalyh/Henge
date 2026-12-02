#include "../loader/tl_loader.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc != 2) return 99;
    static TlHost host;
    if (tl_host_init_split(&host, 128u << 20)) return 98;
    host.workshop_serial = 1;
    host.processes_as_threads = 1;
    host.no_processes = 1;
    host.strict = 1;
    char *env[] = {"HOME=/tmp", NULL};
    const char *labels[] = {"first","exit","second"};
    int expected[] = {0,7,3};
    for (int i=0;i<3;i++) {
        char err[512] = "";
        char *args[] = {argv[1], (char *)labels[i], NULL};
        int result = tl_workshop_run(&host, argv[1], args, env, err, sizeof err);
        if (result != expected[i]) { fprintf(stderr,"command %d returned %d, expected %d: %s\n",i,result,expected[i],err); return 1; }
    }
    puts("PASS three sequential namespaces and exit codes");
    return 0;
}
