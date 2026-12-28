// macOS process counters. Accept only this project's executable, and stop if its PID is reused.
#include <libproc.h>
#include <mach/mach_time.h>
#include <sys/resource.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <errno.h>
#include <time.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int read_counter(int pid, struct rusage_info_v4 *out) {
    return proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)out);
}
static double to_seconds(uint64_t value) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return (double)value * timebase.numer / timebase.denom / 1e9;
}

static int verify_scale(void) {
    // Cross-check the OS's units once on this machine against CLOCK_PROCESS_CPUTIME_ID.
    struct rusage_info_v4 a, b;
    if (read_counter(getpid(), &a) != 0) return 1;
    struct timespec start = {}, end = {};
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &start);
    volatile unsigned value = 507;
    for (unsigned i = 0; i < 4500000; i++) value = value * 33 + (i & 0xffff);
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &end);
    if (read_counter(getpid(), &b) != 0) return 1;
    double expected = end.tv_sec - start.tv_sec + (end.tv_nsec - start.tv_nsec) / 1e9;
    double measured = to_seconds(b.ri_user_time + b.ri_system_time - a.ri_user_time - a.ri_system_time);
    fprintf(stderr, "Process CPU clock %.6f s / converted counter %.6f s\n", expected, measured);
    return expected > 0 && measured / expected > 0.85 && measured / expected < 1.15 ? 0 : 1;
}

static int valid_path(int pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {}, working[PATH_MAX] = {};
    if (!getcwd(working, sizeof working)) return 0;
    if (proc_pidpath(pid, path, sizeof path) <= 0) return 0;
    size_t base = strlen(working);
    if (strncmp(path, working, base)) return 0;
    const char *tail = path + base;
    return !strcmp(tail, "/build/BarSpace.app/Contents/MacOS/BarSpace") ||
        !strcmp(tail, "/.build/Xcode/Build/Products/Release/BarSpace.app/Contents/MacOS/BarSpace") ||
        !strcmp(tail, "/.build/Xcode/Build/Products/Debug/BarSpace.app/Contents/MacOS/BarSpace");
}
int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--calibrate") == 0) return verify_scale();
    if (argc != 4) return 64;
    int pid = atoi(argv[1]), duration = atoi(argv[2]), step = atoi(argv[3]);
    if (pid <= 1 || step < 1 || duration < step || duration > 86400 || !valid_path(pid)) return 65;
    setvbuf(stdout, NULL, _IOLBF, 0);
    struct rusage_info_v4 last = {};
    uint64_t started = mach_absolute_time(), previous = started;
    puts("epoch,elapsed_s,window_s,cpu_one_core_pct,footprint_mib,rss_mib,idle_wakes_s,interrupt_wakes_s,logical_writes,threads");
    for (;;) {
        struct rusage_info_v4 current;
        if (!valid_path(pid) || read_counter(pid, &current) != 0) return 66;
        if (last.ri_proc_start_abstime && last.ri_proc_start_abstime != current.ri_proc_start_abstime) return 67;
        struct proc_taskinfo task = {};
        if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, sizeof task) != sizeof task) return 68;
        uint64_t stamp = mach_absolute_time();
        double elapsed = to_seconds(stamp - started), dt = to_seconds(stamp - previous);
        double cpu = 0, idle = 0, wake = 0;
        if (last.ri_proc_start_abstime && dt > 0) {
            cpu = 100 * to_seconds((current.ri_user_time + current.ri_system_time) -
                                    (last.ri_user_time + last.ri_system_time)) / dt;
            idle = (current.ri_pkg_idle_wkups - last.ri_pkg_idle_wkups) / dt;
            wake = (current.ri_interrupt_wkups - last.ri_interrupt_wkups) / dt;
        }
        printf("%lld,%.3f,%.3f,%.4f,%.3f,%.3f,%.3f,%.3f,%llu,%d\n",
               (long long)time(NULL), elapsed, last.ri_proc_start_abstime ? dt : 0, cpu,
               (double)current.ri_phys_footprint / 1048576, (double)current.ri_resident_size / 1048576,
               idle, wake, current.ri_logical_writes, task.pti_threadnum);
        if (elapsed >= duration - 0.01) break;
        previous = stamp;
        last = current;
        double wait = duration - elapsed < step ? duration - elapsed : step;
        struct timespec delay = {(time_t)wait, (long)((wait - (time_t)wait) * 1e9)};
        while (nanosleep(&delay, &delay) && errno == EINTR) {}
    }
    return 0;
}
