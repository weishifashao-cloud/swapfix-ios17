//
//  SwapFixRoot.m
//  SwapFix 设置面板（iOS 17 / iPhone SE 2）
//
//  这个越狱环境（jbroot 在 /var/containers/Bundle/Application/jbroot-XXXX）下，
//  PSListController 的 loadSpecifiersFromPlistName: 读不到 Root.plist，
//  所以整套 specifier 全部用代码生成，不再依赖 plist。
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <dispatch/dispatch.h>
#include <sys/sysctl.h>

typedef NS_ENUM(int, PSCellType) {
    kPSGroupCell = 0,
    kPSLinkCell = 1,
    kPSLinkListCell = 2,
    kPSSwitchCell = 6,
    kPSButtonCell = 8,
    kPSEditTextCell = 9,
};

@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(int)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController : UIViewController <UITableViewDataSource, UITableViewDelegate>
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (void)reloadSpecifierID:(NSString *)identifier;
@end

static NSString *const kSuite = @"com.weishi.swapfix";

static NSArray *SFArr(id v)
{
    return [v isKindOfClass:[NSArray class]] ? (NSArray *)v : @[];
}

static NSString *SFStr(id v)
{
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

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

static void SFTouchPrefs(void)
{
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]}
                                     ofItemAtPath:SFPrefsPath() error:nil];
}

// 内核写入总开关：这个文件存在且内容不是 0 才会写内核。
// 守护进程只认它，避免 cfprefsd 缓存把开关状态冲掉。
static NSString *SFEnablePath(void)
{
    return @"/var/mobile/Library/Preferences/com.weishi.swapfix.enabled";
}

static BOOL SFIsEnabled(void)
{
    NSString *s = [NSString stringWithContentsOfFile:SFEnablePath()
                                            encoding:NSUTF8StringEncoding
                                               error:nil];
    if (!s) return NO;
    return ![[s stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:@"0"];
}

static void SFSetEnabled(BOOL on)
{
    [[NSString stringWithFormat:@"%d\n", on ? 1 : 0]
     writeToFile:SFEnablePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [SFDefaults() setBool:on forKey:@"apply_enabled"];
    [SFDefaults() synchronize];
    SFTouchPrefs();
}

static void SFStoreSpecifiers(PSListController *self, NSArray *arr)
{
    // PSListController 的 table 数据源认的是 _specifiers 这个 ivar
    @try {
        [self setValue:arr forKey:@"specifiers"];
    } @catch (NSException *e) {
        (void)e;
    }
    for (Class cls = [PSListController class]; cls; cls = class_getSuperclass(cls)) {
        Ivar iv = class_getInstanceVariable(cls, "_specifiers");
        if (iv) {
            object_setIvar(self, iv, arr);
            break;
        }
    }
}

static NSString *SFBytes(uint64_t b)
{
    if (b >= (1024ULL * 1024 * 1024)) return [NSString stringWithFormat:@"%.1f GB", b / 1073741824.0];
    return [NSString stringWithFormat:@"%.0f MB", b / 1048576.0];
}

// vm.swapusage
static BOOL SFSwapUsage(uint64_t *total, uint64_t *used)
{
    struct {
        uint64_t total, avail, used;
        uint32_t pagesize;
        int32_t encrypted;
    } u;
    memset(&u, 0, sizeof(u));
    size_t len = sizeof(u);
    if (sysctlbyname("vm.swapusage", &u, &len, NULL, 0) != 0) return NO;
    if (total) *total = u.total;
    if (used) *used = u.used;
    return YES;
}

static int SFIntSysctl(const char *name)
{
    int v = -1;
    size_t len = sizeof(v);
    if (sysctlbyname(name, &v, &len, NULL, 0) != 0) return -1;
    return v;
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

@interface SwapFixAppPicker : UIViewController
@end

@interface SwapFixCapacityPicker : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end

@implementation SwapFixCapacityPicker {
    UITableView *_table;
    NSArray<NSNumber *> *_values;
    NSArray<NSString *> *_titles;
}

// Preferences 私有流程会调这些 selector；我们是普通 VC，全部做空实现兜底
- (instancetype)initForContentSize:(CGSize)size
{
    return [self init];
}
- (void)setParentController:(id)parent { (void)parent; }
- (void)setRootController:(id)root { (void)root; }
- (void)setSpecifier:(id)spec { (void)spec; }
- (id)parentController { return nil; }
- (id)rootController { return nil; }
- (id)specifier { return nil; }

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
    SFTouchPrefs();
    [tableView reloadData];
}
@end

#pragma mark - 根页面

@interface SwapFixRoot : PSListController
@end

@implementation SwapFixRoot {
    NSMutableArray<PSSpecifier *> *_built;
}

- (PSSpecifier *)groupWithName:(NSString *)name footer:(NSString *)footer
{
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:name];
    if (footer.length) [g setProperty:footer forKey:@"footerText"];
    return g;
}

// PSButtonCell 的可用性取决于 PSSpecifier 的 action 这个 SEL 成员（不是属性字典）。
// 这里用 setAction: / 直接写 ivar 两条路都试一次；sfid 仍留着，选中后由
// tableView:didSelectRow 接管（能收到就自己处理，收不到至少 cell 本身可点）。
static void SFSetButtonAction(PSSpecifier *spec, NSString *name)
{
    if (!name.length) return;
    SEL act = NSSelectorFromString(name);
    SEL setter = NSSelectorFromString(@"setAction:");
    if ([spec respondsToSelector:setter]) {
        ((void (*)(id, SEL, SEL))objc_msgSend)(spec, setter, act);
    } else {
        Ivar iv = class_getInstanceVariable([PSSpecifier class], "action");
        if (iv) object_setIvar(spec, iv, (__bridge id)(void *)act);
    }
    [spec setProperty:name forKey:@"action"];
}

- (PSSpecifier *)buttonWithTitle:(NSString *)title
                          action:(NSString *)action
                            sfid:(NSString *)sfid
{
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:title
                                                    target:self
                                                       set:NULL
                                                       get:NULL
                                                    detail:nil
                                                      cell:kPSButtonCell
                                                      edit:nil];
    SFSetButtonAction(s, action);
    [s setProperty:sfid forKey:@"sfid"];
    return s;
}

- (PSSpecifier *)linkWithTitle:(NSString *)title detailClass:(NSString *)cls
{
    Class c = NSClassFromString(cls);
    if (!c) return nil;
    return [PSSpecifier preferenceSpecifierNamed:title
                                          target:self
                                             set:NULL
                                             get:NULL
                                          detail:c
                                            cell:kPSLinkCell
                                            edit:nil];
}

// 原生值选择页：Preferences 自带的 PSListItemsController，不再自己写 VC。
- (PSSpecifier *)choiceRowWithTitle:(NSString *)title
                                key:(NSString *)key
                             values:(NSArray *)values
                             titles:(NSArray *)titles
                            current:(id)current
{
    Class detail = NSClassFromString(@"PSListItemsController");
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:title
                                                    target:self
                                                       set:NULL
                                                       get:NULL
                                                    detail:detail
                                                      cell:kPSLinkListCell
                                                      edit:nil];
    [s setProperty:key forKey:@"key"];
    [s setProperty:kSuite forKey:@"defaults"];
    [s setProperty:(current ?: values.firstObject) forKey:@"default"];
    [s setProperty:values forKey:@"values"];
    [s setProperty:titles forKey:@"titles"];
    [s setProperty:values forKey:@"validValues"];
    [s setProperty:titles forKey:@"validTitles"];
    return s;
}

// 原生输入行：直接写 defaults，不需要任何自定义页面
- (PSSpecifier *)textRowWithTitle:(NSString *)title
                              key:(NSString *)key
                      placeholder:(NSString *)placeholder
{
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:title
                                                    target:self
                                                       set:NULL
                                                       get:NULL
                                                    detail:nil
                                                      cell:kPSEditTextCell
                                                      edit:nil];
    [s setProperty:key forKey:@"key"];
    [s setProperty:kSuite forKey:@"defaults"];
    [s setProperty:@"" forKey:@"default"];
    if (placeholder.length) [s setProperty:placeholder forKey:@"placeholder"];
    return s;
}

- (PSSpecifier *)switchWithTitle:(NSString *)title
                             key:(NSString *)key
                             get:(SEL)get
                             set:(SEL)set
{
    return [PSSpecifier preferenceSpecifierNamed:title
                                          target:self
                                             set:set
                                             get:get
                                          detail:nil
                                            cell:kPSSwitchCell
                                            edit:nil];
}

- (NSString *)statusText
{
    NSMutableString *s = [NSMutableString string];

    uint64_t total = 0, used = 0;
    if (SFSwapUsage(&total, &used)) {
        [s appendFormat:@"swap 总 %@ · 已用 %@", SFBytes(total), SFBytes(used)];
    } else {
        [s appendString:@"swap 用量读不到"];
    }

    int frozen = SFIntSysctl("kern.memorystatus_freeze_count");
    if (frozen >= 0) [s appendFormat:@" · 已冻结 %d", frozen];

    NSData *d = [NSData dataWithContentsOfFile:SFStatusPath()];
    if (!d) {
        [s appendString:@"\n守护进程还没写过状态，重启一次或点「立即重新应用」。"];
        return s;
    }
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) {
        [s appendString:@"\n状态文件解析失败。"];
        return s;
    }

    NSArray *applied = SFArr(j[@"applied"]);
    NSArray *skipped = SFArr(j[@"skipped"]);
    NSArray *errors = SFArr(j[@"errors"]);

    NSNumber *ts = [j[@"time"] isKindOfClass:[NSNumber class]] ? j[@"time"] : @0;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm";
    NSString *when = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts.doubleValue]];

    [s appendFormat:@"\n%@：成功 %lu · 跳过 %lu · 失败 %lu",
     when, (unsigned long)applied.count, (unsigned long)skipped.count, (unsigned long)errors.count];

    NSString *loadError = SFStr(j[@"loadError"]);
    if (loadError.length) [s appendFormat:@"\n内核访问不可用：%@", loadError];
    if (errors.count) [s appendFormat:@"\n⚠︎ %@", [errors componentsJoinedByString:@" / "]];
    return s;
}

- (void)build
{
    NSMutableArray *arr = [NSMutableArray array];

    [arr addObject:[self groupWithName:@"状态" footer:[self statusText]]];
    [arr addObject:[self buttonWithTitle:@"查看探测报告" action:@"showReport:" sfid:@"report"]];
    [arr addObject:[self buttonWithTitle:@"立即重新应用" action:@"reapply:" sfid:@"reapply"]];

    [arr addObject:[self groupWithName:@"内核调整"
                                footer:@"默认关闭：装完只探测、不写内核。先看「查看探测报告」，"
                                        @"确认 kernel base 与各参数地址合理，再打开这个开关。"
                                        @"关闭后已写入的参数要在重启后恢复默认。"]];
    [arr addObject:[self switchWithTitle:@"启用内核调整"
                                    key:@"apply_enabled"
                                    get:@selector(applyEnabledValue:)
                                    set:@selector(setApplyEnabledValue:specifier:)]];

    [arr addObject:[self groupWithName:@"虚拟内存"
                                footer:@"最多允许多少个 128MB 的 swapfile。SE2 只有 3GB 内存，建议 1–2GB。缩容需要重启手机。"]];
    [arr addObject:[self choiceRowWithTitle:@"swap 容量"
                                        key:@"swap_gb"
                                     values:@[@0.5, @1.0, @2.0, @3.0]
                                     titles:@[@"512 MB（4 个文件）", @"1 GB（8 个文件）", @"2 GB（16 个文件）", @"3 GB（24 个文件）"]
                                    current:({ double g = [SFDefaults() doubleForKey:@"swap_gb"]; g > 0 ? @(g) : @2.0; })]];

    PSSpecifier *sw = [self switchWithTitle:@"iPad 式整 App 换出"
                                        key:@"swap_all_apps"
                                        get:@selector(swapAllValue:)
                                        set:@selector(setSwapAllValue:specifier:)];
    [arr addObject:sw];

    [arr addObject:[self groupWithName:@"实验"
                                footer:@"iOS 17 把「冻结的 App 能否写到 swapfile」固定在启动时的 vm_config.freezer_swap_is_active 上。打开后运行时改写这个标志；定位不到唯一候选地址时会拒绝写入。"]];
    PSSpecifier *vm = [self switchWithTitle:@"强制 iPad swap 通路"
                                        key:@"patch_vm_config"
                                        get:@selector(vmConfigValue:)
                                        set:@selector(setVMConfigValue:specifier:)];
    [arr addObject:vm];

    [arr addObject:[self groupWithName:@"后台保护"
                                footer:@"填 Bundle ID，多个用英文逗号分隔，例如 com.tencent.xin,com.apple.mobilesafari。"
                                        @"列表里的 App 退到后台时 jetsam 档位抬到 95，内存紧张时系统先杀别的；前台不受影响。留空则完全不干预。"]];
    [arr addObject:[self textRowWithTitle:@"保护 App"
                                      key:@"protect_bids_text"
                              placeholder:@"com.tencent.xin,com.apple.mobilesafari"]];

    _built = arr;
    SFStoreSpecifiers(self, _built);
}

- (NSArray *)specifiers
{
    if (!_built) [self build];
    else _built[0] = [self groupWithName:@"状态" footer:[self statusText]];
    SFStoreSpecifiers(self, _built);
    return _built;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"SwapFix";
    [self build];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if ((NSUInteger)indexPath.row < _built.count) {
        PSSpecifier *sp = _built[indexPath.row];
        NSString *sfid = [sp propertyForKey:@"sfid"];
        if (sfid.length) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            if ([sfid isEqualToString:@"capacity"])      [self openCapacity:sp];
            else if ([sfid isEqualToString:@"apps"])     [self openApps:sp];
            else if ([sfid isEqualToString:@"report"])   [self showReport:sp];
            else if ([sfid isEqualToString:@"reapply"])  [self reapply:sp];
            return;
        }
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    if (_built.count) _built[0] = [self groupWithName:@"状态" footer:[self statusText]];
    SFStoreSpecifiers(self, _built);
    [self reloadSpecifiers];
}

#pragma mark 动作

- (void)showReport:(PSSpecifier *)spec
{
    NSMutableString *s = [NSMutableString string];
    NSData *d = [NSData dataWithContentsOfFile:SFStatusPath()];
    NSDictionary *j = nil;
    if (d) j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];

    if ([j isKindOfClass:[NSDictionary class]]) {
        [s appendFormat:@"device: %@\nos: %@\nbase: %@\nswapQuad: %@\nvm_config: %@\n\n",
         SFStr(j[@"device"]), SFStr(j[@"osversion"]), SFStr(j[@"base"]),
         SFStr(j[@"swapQuad"]), SFStr(j[@"vmConfig"])];
        [s appendString:@"--- 定位 ---\n"];
        for (NSString *line in SFArr(j[@"log"])) [s appendFormat:@"%@\n", line];
        [s appendString:@"\n--- 应用 ---\n"];
        for (NSString *line in SFArr(j[@"applied"])) [s appendFormat:@"[OK] %@\n", line];
        for (NSString *line in SFArr(j[@"skipped"])) [s appendFormat:@"[--] %@\n", line];
        for (NSString *line in SFArr(j[@"errors"])) [s appendFormat:@"[!!] %@\n", line];
    } else {
        [s appendString:@"还没有状态文件。\n/var/mobile/Library/Preferences/com.weishi.swapfix.status.json"];
    }

    SwapFixReportController *vc = [SwapFixReportController new];
    vc.text = s;
    [self.navigationController pushViewController:vc animated:YES];
}

// 优先用当前导航栈；万一这个越狱环境里 navigationController 为 nil，
// 就自己包一层导航模态present，保证一定能进去
- (void)sf_push:(UIViewController *)vc
{
    if (self.navigationController) {
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    vc.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(sf_dismiss:)];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)sf_dismiss:(id)sender
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)openCapacity:(PSSpecifier *)spec
{
    [self sf_push:[SwapFixCapacityPicker new]];
}

- (void)openApps:(PSSpecifier *)spec
{
    [self sf_push:[SwapFixAppPicker new]];
}

- (void)reapply:(PSSpecifier *)spec
{
    [SFDefaults() setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"last_request"];
    [SFDefaults() synchronize];
    SFTouchPrefs();

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已通知守护进程"
                                                              message:@"约 5 秒后重新应用，稍后回来看状态。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark 开关

- (id)applyEnabledValue:(PSSpecifier *)spec
{
    return @(SFIsEnabled());
}

- (void)setApplyEnabledValue:(id)value specifier:(PSSpecifier *)spec
{
    if (![value boolValue]) {
        SFSetEnabled(NO);
        [self reloadSpecifiers];
        return;
    }

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"确认写入内核？"
                         message:@"打开后守护进程会按目标值改写内核变量"
                                 @"（swapfile 上限、回收阈值、freezer 参数）。"
                                 @"地址全部经过 sysctl 实值校验，校验不过会跳过，但仍建议先看过探测报告。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                      handler:^(UIAlertAction *x) {
        [self reloadSpecifiers];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"确认写入" style:UIAlertActionStyleDestructive
                                      handler:^(UIAlertAction *x) {
        SFSetEnabled(YES);
        [self reloadSpecifiers];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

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
    SFTouchPrefs();
}

- (id)vmConfigValue:(PSSpecifier *)spec
{
    return @([SFDefaults() boolForKey:@"patch_vm_config"]);
}

- (void)setVMConfigValue:(id)value specifier:(PSSpecifier *)spec
{
    if (![value boolValue]) {
        [SFDefaults() setBool:NO forKey:@"patch_vm_config"];
        [SFDefaults() synchronize];
        SFTouchPrefs();
        return;
    }

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"实验选项"
                         message:@"iOS 17 的 vm_config.freezer_swap_is_active 是启动时定死的。"
                                 @"打开后会在运行时改这个内核标志，让冻结的 App 真正写盘。"
                                 @"定位不到唯一候选地址时守护进程会拒绝写入。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                      handler:^(UIAlertAction *x) {
        [self reloadSpecifiers];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"仍然打开" style:UIAlertActionStyleDestructive
                                      handler:^(UIAlertAction *x) {
        [SFDefaults() setBool:YES forKey:@"patch_vm_config"];
        [SFDefaults() synchronize];
        SFTouchPrefs();
        [self reloadSpecifiers];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

@end
