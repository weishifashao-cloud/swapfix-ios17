//
//  sf_protect.h
//  SwapFix for iOS 17
//

#import <Foundation/Foundation.h>

@interface SFProtect : NSObject

// 把 protect_bids 里的 App 抬到 jetsam 95；返回本次调整的条数
+ (NSInteger)tickWithProtectSet:(NSSet<NSString *> *)bids
                          dryRun:(BOOL)dryRun
                            log:(NSMutableArray<NSString *> *)log;

@end
