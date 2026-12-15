//
//  XYBTLog.h
//  轻量文件日志：/var/mobile/Library/BigTime.log，真机定位用。
//  生命周期/安装/异常用 XYBTLogAlways 强制落盘；高频回调可用 XYBTLog（受 debug 开关控制，默认也落盘以便首版定位）。
//

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

void XYBTLogInit(void);
void XYBTLogAlways(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void XYBTLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#ifdef __cplusplus
}
#endif
