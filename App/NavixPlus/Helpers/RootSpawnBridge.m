//
//  RootSpawnBridge.m
//  NavixPlus
//

#import "RootSpawnBridge.h"
#import <spawn.h>
#import <sys/wait.h>
#import <errno.h>

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

int NavixSpawnPrivileged(NSString *path, NSArray<NSString *> *args) {
    if (!path || path.length == 0) return -1;

    NSMutableArray<NSString *> *argvList = [NSMutableArray arrayWithObject:path.lastPathComponent];
    if (args) {
        [argvList addObjectsFromArray:args];
    }

    NSUInteger count = argvList.count;
    char **cArgs = (char **)malloc((count + 1) * sizeof(char *));
    if (!cArgs) return -1;

    for (NSUInteger i = 0; i < count; i++) {
        cArgs[i] = strdup([argvList[i] UTF8String]);
    }
    cArgs[count] = NULL;

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);

    pid_t pid = 0;
    int err = posix_spawn(&pid, [path UTF8String], NULL, &attr, (char * const *)cArgs, NULL);
    posix_spawnattr_destroy(&attr);

    for (NSUInteger i = 0; i < count; i++) {
        free(cArgs[i]);
    }
    free(cArgs);

    if (err != 0) {
        return err;
    }

    int status = -1;
    do {
        if (waitpid(pid, &status, 0) != -1) {
            if (WIFEXITED(status)) return WEXITSTATUS(status);
            return -2;
        }
    } while (errno == EINTR);
    return -3;
}
