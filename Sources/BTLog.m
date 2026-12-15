//
//  BTLog.m
//

#import "BTLog.h"
#import <sys/stat.h>
#import <unistd.h>

// 主日志放 /var/mobile/ 根下（与真机稳定的 LockTime 一致，该目录 mobile 可写），
// 旧路径 /var/mobile/Library/BigTime.log 作为兼容副本。
static NSString *const kBTLogPathPrimary = @"/var/mobile/BigTime.log";
static NSString *const kBTLogPathLegacy  = @"/var/mobile/Library/BigTime.log";
static BOOL gBTLogReady = NO;

static void BTEnsureWritable(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (fd >= 0) {
        close(fd);
        chmod(path.fileSystemRepresentation, 0666);
    }
}

void BTLogInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBTLogReady = YES;
        BTEnsureWritable(kBTLogPathPrimary);
        BTEnsureWritable(kBTLogPathLegacy);
    });
}

static void BTWriteOne(NSString *path, NSString *line) {
    const char *utf8 = line.UTF8String;
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (fd >= 0) {
        write(fd, utf8, strlen(utf8));
        close(fd);
    }
}

static void BTWrite(NSString *level, NSString *msg) {
    if (!gBTLogReady) BTLogInit();
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                      [f stringFromDate:[NSDate date]], level, msg];
    // 主路径 + 旧路径双写，任一可写即可留下日志
    BTWriteOne(kBTLogPathPrimary, line);
    BTWriteOne(kBTLogPathLegacy, line);
    // 同时进系统日志（控制台/Console.app 可查）
    NSLog(@"[BigTime] %@", msg);
}

void BTLog(NSString *format, ...) {
    va_list ap; va_start(ap, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    BTWrite(@"D", msg);
}

void BTLogAlways(NSString *format, ...) {
    va_list ap; va_start(ap, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    BTWrite(@"I", msg);
}
