//
//  SwapFixRoot.m
//  SwapFix 设置面板（iOS 17 / iPhone SE 2）
//
//  这个越狱环境下 Preferences 的 PSListController 行为不可靠：
//    - loadSpecifiersFromPlistName: 读不到 Root.plist
//    - 没有 detail / action 的行不会被判为可选中，覆写 didSelect 也收不到
//  所以整个面板改成纯 UIKit：UIViewController + UITableView，
//  不引用任何 Preferences 私有类。
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <dispatch/dispatch.h>
#include <sys/sysctl.h>
#import <dlfcn.h>

static NSString *const kSuite = @"com.weishi.swapfix";

#pragma mark - 工具

static NSString *SFStr(id v)
{
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static NSArray *SFArr(id v)
{
    return [v isKindOfClass:[NSArray class]] ? (NSArray *)v : @[];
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

static NSString *SFBytes(uint64_t b)
{
    if (b >= (1024ULL * 1024 * 1024)) return [NSString stringWithFormat:@"%.1f GB", b / 1073741824.0];
    return [NSString stringWithFormat:@"%.0f MB", b / 1048576.0];
}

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

static NSString *SFEnablePath(void)
{
    return @"/var/mobile/Library/Preferences/com.weishi.swapfix.enabled";
}

static BOOL SFEnabledFlag(void)
{
    NSString *str = [NSString stringWithContentsOfFile:SFEnablePath()
                                              encoding:NSUTF8StringEncoding error:nil];
    if (!str) return NO;
    NSString *t = [str stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return ![t isEqualToString:@"0"];
}

static void SFSetEnabledFlag(BOOL on)
{
    [[NSString stringWithFormat:@"%d\n", on ? 1 : 0]
     writeToFile:SFEnablePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static double SFCurrentGB(void)
{
    double g = [SFDefaults() doubleForKey:@"swap_gb"];
    return g > 0 ? g : 2.0;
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

#pragma mark - 容量选择（纯 UIKit）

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
    self.view.backgroundColor = [UIColor systemBackgroundColor];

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

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return @"每个 swapfile 128MB";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return @"SE2 只有 3GB 内存，建议 1–2GB。容量越大后台越能扛，但闪存写入也越多；缩容需要重启手机。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"c"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"c"];
    cell.textLabel.text = _titles[indexPath.row];
    BOOL on = fabs(SFCurrentGB() - _values[indexPath.row].doubleValue) < 0.01;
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

#pragma mark - 保护 App 选择器（纯 UIKit）

@interface SwapFixAppPicker : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@end

@implementation SwapFixAppPicker {
    UITableView *_table;
    UISearchBar *_search;
    NSArray<NSDictionary *> *_all;
    NSArray<NSDictionary *> *_shown;
    NSMutableSet<NSString *> *_selected;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"保护 App";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    _search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 56)];
    _search.delegate = self;
    _search.placeholder = @"搜索 App";
    _search.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_search];

    _table = [[UITableView alloc] initWithFrame:CGRectMake(0, 56, self.view.bounds.size.width,
                                                          self.view.bounds.size.height - 56)
                                          style:UITableViewStylePlain];
    _table.dataSource = self;
    _table.delegate = self;
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _table.tableFooterView = [[UIView alloc] init];
    [self.view addSubview:_table];

    NSArray *saved = [SFDefaults() arrayForKey:@"protect_bids"];
    _selected = [NSMutableSet setWithArray:saved ?: @[]];
    _all = @[];
    _shown = @[];
    [self loadApps];
}

- (void)loadApps
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);

        NSMutableArray *out = [NSMutableArray array];
        Class WS = NSClassFromString(@"LSApplicationWorkspace");
        id ws = [WS respondsToSelector:@selector(defaultWorkspace)] ? [WS performSelector:@selector(defaultWorkspace)] : nil;
        if ([ws respondsToSelector:@selector(allInstalledApplications)]) {
            NSArray *apps = [ws performSelector:@selector(allInstalledApplications)];
            for (id app in apps) {
                NSString *bid = nil, *name = nil;
                NSURL *url = nil;
                @try {
                    bid = [app valueForKey:@"bundleIdentifier"];
                    name = [app valueForKey:@"localizedName"];
                    url = [app valueForKey:@"bundleURL"];
                } @catch (NSException *e) { (void)e; }
                if (!bid.length) continue;
                if ([bid hasPrefix:@"com.apple."]) continue;
                if (![url.path containsString:@"/Bundle/Application/"]) continue;
                if (!name.length) name = bid;
                [out addObject:@{@"bid": bid, @"name": name}];
            }
        }

        [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];

        dispatch_async(dispatch_get_main_queue(), ^{
            self->_all = out;
            self->_shown = out;
            [self->_table reloadData];
        });
    });
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText
{
    NSString *q = [searchText lowercaseString];
    if (q.length == 0) {
        _shown = _all;
    } else {
        NSMutableArray *m = [NSMutableArray array];
        for (NSDictionary *d in _all) {
            if ([[d[@"name"] lowercaseString] containsString:q] ||
                [[d[@"bid"] lowercaseString] containsString:q]) {
                [m addObject:d];
            }
        }
        _shown = m;
    }
    [_table reloadData];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar
{
    [searchBar resignFirstResponder];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _shown.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
    NSDictionary *d = _shown[indexPath.row];
    cell.textLabel.text = d[@"name"];
    cell.detailTextLabel.text = d[@"bid"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:10];
    cell.accessoryType = [_selected containsObject:d[@"bid"]] ? UITableViewCellAccessoryCheckmark
                                                              : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *bid = _shown[indexPath.row][@"bid"];
    if ([_selected containsObject:bid]) [_selected removeObject:bid];
    else [_selected addObject:bid];

    [SFDefaults() setObject:_selected.allObjects forKey:@"protect_bids"];
    [SFDefaults() synchronize];
    SFTouchPrefs();
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return @"勾选后，这些 App 退到后台时 jetsam 档位会被抬到 95：内存紧张时系统先杀别的 App。前台 App 永远不受影响。";
}
@end

#pragma mark - 根页面（自定义 UITableView，但继承 PSViewController 以贴合 Preferences 的调用约定）

// Preferences 里所有设置页的基类。只声明、不实现，运行时由 Preferences 提供。
@interface PSViewController : UIViewController
@end

@interface SwapFixRoot : PSViewController <UITableViewDataSource, UITableViewDelegate>
@end

@implementation SwapFixRoot {
    UITableView *_table;
    NSArray<NSArray<NSDictionary *> *> *_sections;
    NSString *_statusText;
    NSTimer *_refreshTimer;
}

#pragma mark 状态文案

- (NSString *)statusText
{
    NSMutableString *s = [NSMutableString string];

    // “总”按设置里选的容量固定显示（2GB -> 2048M），
    // “已用”取 vm.swapusage 的实时值，百分比也按配置总量算。
    double gb = SFCurrentGB();
    uint64_t capM = (uint64_t)llround(gb * 1024.0);
    if (capM == 0) capM = 2048;

    uint64_t total = 0, used = 0;
    BOOL ok = SFSwapUsage(&total, &used);
    uint64_t usedM = ok ? used / (1024ULL * 1024) : 0;
    if (usedM > capM) usedM = capM;          // 极端情况下防止超过 100%

    double pct = capM ? (usedM * 100.0 / (double)capM) : 0.0;
    if (ok) {
        [s appendFormat:@"swap 已用 %lluM / 总 %lluM（%.1f%%）", usedM, capM, pct];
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
    NSArray *errors = SFArr(j[@"errors"]);
    NSNumber *ts = [j[@"time"] isKindOfClass:[NSNumber class]] ? j[@"time"] : @0;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm";
    NSString *when = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts.doubleValue]];

    [s appendFormat:@"\n%@：成功 %lu · 失败 %lu",
     when, (unsigned long)applied.count, (unsigned long)errors.count];

    NSString *loadError = SFStr(j[@"loadError"]);
    if (loadError.length) [s appendFormat:@"\n内核访问不可用：%@", loadError];
    if (errors.count) [s appendFormat:@"\n⚠︎ %@", [errors componentsJoinedByString:@" / "]];
    return s;
}

#pragma mark 数据源

- (void)rebuild
{
    _sections = @[
        @[ @{@"kind": @0, @"title": @"查看探测报告", @"sfid": @"report"},
           @{@"kind": @0, @"title": @"立即重新应用", @"sfid": @"reapply"} ],
        @[ @{@"kind": @1, @"title": @"启用内核调整", @"key": @"apply_enabled", @"def": @NO} ],
        @[ @{@"kind": @0, @"title": @"swap 容量", @"sfid": @"capacity", @"value": [NSString stringWithFormat:@"%g GB", SFCurrentGB()]},
           @{@"kind": @1, @"title": @"iPad 式整 App 换出", @"key": @"swap_all_apps", @"def": @YES} ],
        @[ @{@"kind": @1, @"title": @"强制 iPad swap 通路", @"key": @"patch_vm_config", @"def": @NO} ],
        @[ @{@"kind": @0, @"title": @"选择保护 App", @"sfid": @"apps"} ],
    ];
    [_table reloadData];
}

- (NSString *)headerForSection:(NSInteger)section
{
    switch (section) {
        case 1: return @"内核调整";
        case 2: return @"虚拟内存";
        case 3: return @"实验";
        case 4: return @"后台保护";
        default: return nil;
    }
}

- (NSString *)footerForSection:(NSInteger)section
{
    switch (section) {
        case 0: return _statusText ?: @"";
        case 1: return @"默认关闭：装完只探测、不写内核。先看上面的探测报告，确认 kernel base 与各参数地址合理，再打开这个开关。";
        case 2: return @"容量决定最多多少个 128MB swapfile；SE2 建议 1–2GB，缩容需要重启手机。";
        case 3: return @"iOS 17 把「冻结的 App 能否写到 swapfile」固定在启动时的 vm_config.freezer_swap_is_active 上，打开后运行时改写这个标志。";
        case 4: return @"勾选后，这些 App 退到后台时 jetsam 档位抬到 95；前台不受影响。";
        default: return nil;
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return _sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _sections[section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return [self headerForSection:section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return [self footerForSection:section];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *row = _sections[indexPath.section][indexPath.row];
    NSInteger kind = [row[@"kind"] integerValue];

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"row"];
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = [UIColor labelColor];
    cell.textLabel.text = row[@"title"];
    cell.detailTextLabel.text = row[@"value"];

    if (kind == 1) {
        UISwitch *sw = [[UISwitch alloc] init];
        NSString *key = row[@"key"];
        if ([key isEqualToString:@"apply_enabled"]) {
            sw.on = SFEnabledFlag();
        } else {
            id saved = [SFDefaults() objectForKey:key];
            sw.on = saved ? [SFDefaults() boolForKey:key] : [row[@"def"] boolValue];
        }
        sw.tag = indexPath.section * 100 + indexPath.row;
        [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (row[@"value"]) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.textColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:1.0];
    }
    return cell;
}

#pragma mark 交互

- (void)switchChanged:(UISwitch *)sw
{
    NSInteger s = sw.tag / 100, r = sw.tag % 100;
    if (s >= (NSInteger)_sections.count || r >= (NSInteger)_sections[s].count) return;
    NSDictionary *row = _sections[s][r];
    NSString *key = row[@"key"];

    if ([key isEqualToString:@"apply_enabled"] && sw.on) {
        sw.on = NO;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"确认写入内核？"
                             message:@"打开后守护进程会按目标值改写内核变量（swapfile 上限、回收阈值、freezer 参数）。"
                                     @"地址都经过校验，校验不过会跳过，但仍建议先看过探测报告。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"确认写入" style:UIAlertActionStyleDestructive
                                          handler:^(UIAlertAction *x) {
            SFSetEnabledFlag(YES);
            [SFDefaults() setBool:YES forKey:@"apply_enabled"];
            [SFDefaults() synchronize];
            SFTouchPrefs();
            [self rebuild];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    if ([key isEqualToString:@"patch_vm_config"] && sw.on) {
        sw.on = NO;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"实验选项"
                             message:@"运行时改写 vm_config.freezer_swap_is_active，让冻结的 App 真正写盘。"
                                     @"定位不到唯一候选地址时守护进程会拒绝写入。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"仍然打开" style:UIAlertActionStyleDestructive
                                          handler:^(UIAlertAction *x) {
            [SFDefaults() setBool:YES forKey:@"patch_vm_config"];
            [SFDefaults() synchronize];
            SFTouchPrefs();
            [self rebuild];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    if ([key isEqualToString:@"apply_enabled"]) SFSetEnabledFlag(sw.on);
    [SFDefaults() setBool:sw.on forKey:key];
    [SFDefaults() synchronize];
    SFTouchPrefs();
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = _sections[indexPath.section][indexPath.row];
    NSString *sfid = row[@"sfid"];
    if (!sfid.length) return;

    if ([sfid isEqualToString:@"capacity"]) {
        [self push:[SwapFixCapacityPicker new]];
    } else if ([sfid isEqualToString:@"apps"]) {
        [self push:[SwapFixAppPicker new]];
    } else if ([sfid isEqualToString:@"report"]) {
        [self showReport];
    } else if ([sfid isEqualToString:@"reapply"]) {
        [SFDefaults() setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"last_request"];
        [SFDefaults() synchronize];
        SFTouchPrefs();
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已通知守护进程"
                                                                  message:@"约 5 秒后重新应用。"
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
}

- (void)push:(UIViewController *)vc
{
    if (self.navigationController) {
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    vc.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(dismissModal:)];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)dismissModal:(id)sender
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showReport
{
    NSMutableString *s = [NSMutableString string];
    NSData *d = [NSData dataWithContentsOfFile:SFStatusPath()];
    NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;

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
    [self push:vc];
}

#pragma mark 生命周期

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"SwapFix";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    _table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    _table.dataSource = self;
    _table.delegate = self;
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_table];

    _statusText = [self statusText];
    [self rebuild];
}

- (void)refreshStatus:(BOOL)force
{
    NSString *t = [self statusText];
    if (force || ![_statusText isEqualToString:t]) {
        _statusText = t;
        [_table reloadData];
    }
}

- (void)refreshTick:(NSTimer *)t
{
    [self refreshStatus:NO];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self refreshStatus:YES];
    [self rebuild];

    [_refreshTimer invalidate];
    _refreshTimer = [NSTimer timerWithTimeInterval:2.0
                                            target:self
                                          selector:@selector(refreshTick:)
                                          userInfo:nil
                                           repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_refreshTimer forMode:NSRunLoopCommonModes];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [_refreshTimer invalidate];
    _refreshTimer = nil;
}
@end
