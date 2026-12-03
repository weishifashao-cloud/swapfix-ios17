//
//  sf_apply.h
//  SwapFix for iOS 17
//

#import <Foundation/Foundation.h>
#import "sf_kernel.h"
#import "sf_locate.h"

@interface SFApplyResult : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *applied;
@property (nonatomic, strong) NSMutableArray<NSString *> *skipped;
@property (nonatomic, strong) NSMutableArray<NSString *> *errors;
@property (nonatomic, assign) BOOL swapActive;
@end

@interface SFApply : NSObject

// targets:
//   swap_gb          (double)  期望容量
//   swap_all_apps    (BOOL)    是否打开 iPad 式整 App 换出
//   patch_vm_config  (BOOL)    实验：是否改写 vm_config.freezer_swap_is_active
//   probe_only       (BOOL)    只探测不写
+ (SFApplyResult *)applyKernel:(SFKernel *)kernel
                        locator:(SFLocator *)locator
                        targets:(NSDictionary *)targets;

@end
