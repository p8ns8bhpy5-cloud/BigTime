//
//  BTLog.h
//

#import <Foundation/Foundation.h>

void BTLogInit(void);
void BTLog(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
void BTLogAlways(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
