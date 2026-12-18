// Read the resource counters for the test driver's own helper.
#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    char *end;
    errno = 0;
    long pid = strtol(argv[1], &end, 10);
    if (errno || *end || pid <= 1 || pid > INT_MAX) return 2;
    struct rusage_info_v2 usage;
    struct proc_taskinfo task;
    struct proc_fdinfo fds[1024];
    int used = proc_pidinfo((int)pid, PROC_PIDLISTFDS, 0, fds, sizeof fds);
    if (used <= 0 || (size_t)used >= sizeof fds || used % sizeof *fds ||
        proc_pidinfo((int)pid, PROC_PIDTASKINFO, 0, &task, sizeof task) != sizeof task ||
        proc_pid_rusage((int)pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0 ||
        !usage.ri_proc_start_abstime || !usage.ri_phys_footprint || !task.pti_resident_size ||
        !task.pti_threadnum) return 1;
    printf("%llu %llu %llu %zu %d\n", usage.ri_proc_start_abstime, task.pti_resident_size,
           usage.ri_phys_footprint, used / sizeof *fds, task.pti_threadnum);
    return 0;
}
