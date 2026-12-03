//
//  sf_kernel.h
//  SwapFix for iOS 17 (iPhone SE 2 / iPhone12,8 / 21D61)
//
//  内核读写封装：优先 libjailbreak (Dopamine 3.x)，失败则整体降级为只读。
//

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdbool.h>

typedef struct {
    char name[17];
    uint64_t va;
    uint64_t size;
    uint32_t initprot;
} sf_seg_t;

@interface SFKernel : NSObject

@property (nonatomic, readonly) BOOL ready;       // 能否读写内核
@property (nonatomic, readonly) BOOL readOnly;    // 只能读不能写
@property (nonatomic, readonly) uint64_t base;    // kernel __TEXT 基址
@property (nonatomic, readonly) uint64_t slide;   // KASLR slide
@property (nonatomic, readonly) NSString *loadPath;
@property (nonatomic, readonly) NSString *loadError;

- (BOOL)load;

- (uint32_t)read32:(uint64_t)addr;
- (uint64_t)read64:(uint64_t)addr;
- (BOOL)read:(uint64_t)addr buf:(void *)buf len:(size_t)len;

- (BOOL)write32:(uint64_t)addr value:(uint32_t)value;
- (BOOL)write64:(uint64_t)addr value:(uint64_t)value;
- (BOOL)write:(uint64_t)addr buf:(const void *)buf len:(size_t)len;

// 段表（来自 kernel Mach-O load commands）
- (NSArray<NSString *> *)segmentNames;
- (BOOL)segmentNamed:(NSString *)name va:(uint64_t *)va size:(uint64_t *)size;
- (BOOL)sectionNamed:(NSString *)section inSegment:(NSString *)segment va:(uint64_t *)va size:(uint64_t *)size;

// 工具
- (BOOL)isKernelPointer:(uint64_t)p;
- (uint64_t)stripPAC:(uint64_t)p;
- (BOOL)isCodePointer:(uint64_t)p;   // PAC 剥离后落在 __TEXT/__TEXT_EXEC
- (BOOL)isDataPointer:(uint64_t)p;   // PAC 剥离后落在 __DATA*
- (NSString *)describeAddress:(uint64_t)addr;  // "seg.sect" 或 "seg"

@end
