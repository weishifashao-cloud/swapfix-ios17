//
//  sf_locate.h
//  SwapFix for iOS 17
//
//  运行时定位内核参数。原则：只认“能交叉校验”的结果，任何歧义都不写。
//

#import <Foundation/Foundation.h>
#import "sf_kernel.h"

typedef NS_ENUM(NSInteger, SFWidth) {
    SFWidth32 = 4,
    SFWidth64 = 8,
};

@interface SFParam : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *sysctlName;   // 可空
@property (nonatomic, assign) uint64_t addr;
@property (nonatomic, assign) SFWidth width;
@property (nonatomic, assign) BOOL found;
@property (nonatomic, assign) BOOL verified;
@property (nonatomic, assign) uint64_t oldValue;
@property (nonatomic, assign) uint64_t newValue;    // 0 表示不改
@property (nonatomic, assign) BOOL sysctlExists;    // 该版本内核是否还有这个 sysctl
@property (nonatomic, copy) NSString *note;
@end

@interface SFLocator : NSObject

@property (nonatomic, strong) SFKernel *kernel;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SFParam *> *params;
@property (nonatomic, strong) NSMutableArray<NSString *> *log;

- (instancetype)initWithKernel:(SFKernel *)kernel;
- (void)locateAll;

- (SFParam *)paramForKey:(NSString *)key;
- (uint64_t)swapQuad;
- (uint64_t)vmConfigAddr;   // 0 表示没找到/歧义

@end
