//
//  BTLog.m
//

#import "BTLog.h"
#import <sys/stat.h>

static NSString *const kBTLogPath = @"/var/mobile/Library/BigTime.log";
static BOOL gBTLogReady = NO;

void BTLogInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBTLogReady = YES;
        // 确保文件可写
        int fd = open(kBTLogPath.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
        if (fd >= 0) { close(fd); chmod(kBTLogPath.fileSystemRepresentation, 0666); }
    });
}

static void BTWrite(NSString *level, NSString *msg) {
    if (!gBTLogReady) BTLogInit();
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                      [f stringFromDate:[NSDate date]], level, msg];
    const char *utf8 = line.UTF8String;
    int fd = open(kBTLogPath.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (fd >= 0) {
        write(fd, utf8, strlen(utf8));
        close(fd);
    }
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
