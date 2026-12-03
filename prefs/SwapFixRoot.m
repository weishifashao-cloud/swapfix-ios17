//
//  SwapFixRoot.m
//  SwapFix 设置面板（iOS 17 / iPhone SE 2）
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <dispatch/dispatch.h>
#include <sys/sysctl.h>

static NSArray *SFArr(id v)
{
    return [v isKindOfClass:[NSArray class]] ? (NSArray *)v : @[];
}

static NSString *SFStr(id v)
{
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

// ---- Preferences 私有类的最小声明（运行时动态解析）----
@interface PSSpecifier : NSObject
+ (instancetype)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (id)specifierForID:(NSString *)identifier;
- (void)reloadSpecifiers;
- (void)reloadSpecifierID:(NSString *)identifier;
@end

static NSString *const kSuite = @"com.weishi.swapfix";

static NSUserDefaults *SFDefaults(void)
{
    static NSUserDefaults *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kSuite];
    });
    return d;
}

static NSString *SFPrefsPath(void)
{
    return @"/var/mobile/Library/Preferences/com.weishi.swapfix.plist";
}

static NSString *SFStatusPath(void)
{
    return @"/var/mobile/Library/Preferences/com.weishi.swapfix.status.json";
}

#pragma mark - 报告页

@interface SwapFixReportController : UIViewController
@property (nonatomic, copy) NSString *text;
@end

@implementation SwapFixReportController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"探测报告";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.text = self.text ?: @"暂无报告";
    tv.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    [self.view addSubview:tv];
}
@end

#pragma mark - 容量选择

@interface SwapFixCapacityPicker : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end

@implementation SwapFixCapacityPicker {
    UITableView *_table;
    NSArray<NSNumber *> *_values;
    NSArray<NSString *> *_titles;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"swap 容量";
    _values = @[@0.5, @1.0, @2.0, @3.0];
    _titles = @[@"512 MB（4 个文件）", @"1 GB（8 个文件）", @"2 GB（16 个文件）", @"3 GB（24 个文件）"];

    _table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    _table.dataSource = self;
    _table.delegate = self;
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_table];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _values.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return @"每个 swapfile 128MB。SE2 只有 3GB 内存，建议 1–2GB；容量越大后台越能扛，但闪存写入也越多。缩容需要重启手机。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"c"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"c"];
    cell.textLabel.text = _titles[indexPath.row];
    double cur = [SFDefaults() doubleForKey:@"swap_gb"];
    if (cur <= 0) cur = 2.0;
    BOOL on = fabs(cur - _values[indexPath.row].doubleValue) < 0.01;
    cell.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [SFDefaults() setDouble:_values[indexPath.row].doubleValue forKey:@"swap_gb"];
    [SFDefaults() synchronize];
    [self touchPrefs];
    [tableView reloadData];
}

- (void)touchPrefs
{
    // 让 daemon 通过 mtime 感知配置变化
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                     ofItemAtPath:SFPrefsPath() error:nil];
}
@end

#pragma mark - 根页面

@interface SwapFixRoot : PSListController
@end

@implementation SwapFixRoot

- (NSArray *)specifiers
{
    NSArray *sp = [super specifiers];
    PSSpecifier *g = [self specifierForID:@"statusGroup"];
    if (g) [g setProperty:[self statusText] forKey:@"footerText"];
    return sp;
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

- (NSString *)statusText
{
    NSData *d = [NSData dataWithContentsOfFile:SFStatusPath()];
    if (!d) return @"守护进程还没有写过状态。装好后重启一次，或点“立即重新应用”。";

    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) return @"状态文件解析失败。";

    NSString *device = SFStr(j[@"device"]) ?: @"?";
    NSString *os = SFStr(j[@"osversion"]) ?: @"?";
    NSArray *applied = SFArr(j[@"applied"]);
    NSArray *skipped = SFArr(j[@"skipped"]);
    NSArray *errors = SFArr(j[@"errors"]);
    NSString *base = SFStr(j[@"base"]) ?: @"0x0";
    NSNumber *ts = [j[@"time"] isKindOfClass:[NSNumber class]] ? j[@"time"] : @0;

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm";
    NSString *when = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts.doubleValue]];

    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"%@ / %@ · base %@\n", device, os, base];

    // swap 用量（vm.swapusage 谁都能读）
    struct { uint64_t total; uint64_t avail; uint64_t used; uint32_t pagesize; int encrypted; char path[64]; } u;
    size_t ulen = sizeof(u);
    if (sysctlbyname("vm.swapusage", &u, &ulen, NULL, 0) == 0) {
        [s appendFormat:@"swap 总 %.0f MB · 已用 %.0f MB\n", u.total / 1048576.0, u.used / 1048576.0];
    }

    [s appendFormat:@"%@：成功 %lu · 跳过 %lu · 失败 %lu",
     when, (unsigned long)applied.count, (unsigned long)skipped.count, (unsigned long)errors.count];
    if (errors.count) {
        [s appendFormat:@"\n⚠︎ %@", [errors componentsJoinedByString:@" / "]];
    }
    NSString *loadError = SFStr(j[@"loadError"]);
    if (loadError.length) {
        [s appendFormat:@"\n内核访问不可用：%@", loadError];
    }
    return s;
}

- (void)showReport:(PSSpecifier *)spec
{
    NSString *text = @"";
    NSData *d = [NSData dataWithContentsOfFile:SFStatusPath()];
    if (d) {
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([j isKindOfClass:[NSDictionary class]]) {
            NSMutableString *s = [NSMutableString string];
            [s appendFormat:@"device: %@\nos: %@\nbase: %@\nswapQuad: %@\nvm_config: %@\n\n",
             SFStr(j[@"device"]), SFStr(j[@"osversion"]), SFStr(j[@"base"]),
             SFStr(j[@"swapQuad"]), SFStr(j[@"vmConfig"])];
            [s appendString:@"--- 定位 ---\n"];
            for (NSString *line in SFArr(j[@"log"])) [s appendFormat:@"%@\n", line];
            [s appendString:@"\n--- 应用 ---\n"];
            for (NSString *line in SFArr(j[@"applied"])) [s appendFormat:@"[OK] %@\n", line];
            for (NSString *line in SFArr(j[@"skipped"])) [s appendFormat:@"[--] %@\n", line];
            for (NSString *line in SFArr(j[@"errors"])) [s appendFormat:@"[!!] %@\n", line];
            text = s;
        }
    }
    SwapFixReportController *vc = [SwapFixReportController new];
    vc.text = text;
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)reapply:(PSSpecifier *)spec
{
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                     ofItemAtPath:SFPrefsPath() error:nil];
    // 若 plist 还不存在，先落一次默认值
    [SFDefaults() synchronize];

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已通知守护进程"
                                                              message:@"约 5 秒后重新应用，可稍后回来看状态。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark 开关

- (id)swapAllValue:(PSSpecifier *)spec
{
    id v = [SFDefaults() objectForKey:@"swap_all_apps"];
    if (v == nil) return @YES;
    return @([SFDefaults() boolForKey:@"swap_all_apps"]);
}

- (void)setSwapAllValue:(id)value specifier:(PSSpecifier *)spec
{
    [SFDefaults() setBool:[value boolValue] forKey:@"swap_all_apps"];
    [SFDefaults() synchronize];
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                     ofItemAtPath:SFPrefsPath() error:nil];
}

- (id)vmConfigValue:(PSSpecifier *)spec
{
    return @([SFDefaults() boolForKey:@"patch_vm_config"]);
}

- (void)setVMConfigValue:(id)value specifier:(PSSpecifier *)spec
{
    if ([value boolValue]) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"实验选项"
                             message:@"iOS 17 的 vm_config.freezer_swap_is_active 是启动时定死的。"
                                     @"打开后会在运行时改这个内核标志，让冻结的 App 真正写盘。"
                                     @"若定位不到唯一候选地址，守护进程会拒绝写入。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *x) {
            [self reloadSpecifiers];
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"仍然打开" style:UIAlertActionStyleDestructive
                                          handler:^(UIAlertAction *x) {
            [SFDefaults() setBool:YES forKey:@"patch_vm_config"];
            [SFDefaults() synchronize];
            [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                             ofItemAtPath:SFPrefsPath() error:nil];
            [self reloadSpecifiers];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    [SFDefaults() setBool:NO forKey:@"patch_vm_config"];
    [SFDefaults() synchronize];
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                     ofItemAtPath:SFPrefsPath() error:nil];
}

@end
