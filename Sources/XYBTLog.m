//
//  XYBTLog.m
//

#import "XYBTLog.h"
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>
#import <pthread.h>

static NSString *const kXYBTLogPath = @"/var/mobile/Library/BigTime.log";
static pthread_mutex_t g_logLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL g_logReady = NO;

void XYBTLogInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            NSString *dir = @"/var/mobile/Library";
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:dir]) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            }
            // 日志文件放开权限，方便 Filza 读取。
            if (![fm fileExistsAtPath:kXYBTLogPath]) {
                [fm createFileAtPath:kXYBTLogPath contents:nil attributes:@{NSFilePosixPermissions: @0666}];
            }
            chmod(kXYBTLogPath.fileSystemRepresentation, 0666);
            g_logReady = YES;
        } @catch (__unused NSException *e) {
            g_logReady = NO;
        }
    });
}

static void XYBTWrite(NSString *level, NSString *message) {
    if (!g_logReady) XYBTLogInit();
    if (!g_logReady) return;
    pthread_mutex_lock(&g_logLock);
    @try {
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"MM-dd HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                          [fmt stringFromDate:[NSDate date]], level, message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        int fd = open(kXYBTLogPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd >= 0) {
            write(fd, data.bytes, data.length);
            close(fd);
        }
    } @catch (__unused NSException *e) {}
    pthread_mutex_unlock(&g_logLock);
}

void XYBTLogAlways(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    XYBTWrite(@"I", msg);
}

void XYBTLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    XYBTWrite(@"D", msg);
}
