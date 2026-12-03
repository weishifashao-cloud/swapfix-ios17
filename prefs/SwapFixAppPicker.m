//
//  SwapFixAppPicker.m
//  SwapFix 保护 App 选择器
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <math.h>

static NSString *const kSuiteId = @"com.weishi.swapfix";

static NSUserDefaults *APDefaults(void)
{
    static NSUserDefaults *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kSuiteId];
    });
    return d;
}

static void APTouchPrefs(void)
{
    [[NSFileManager defaultManager]
        setAttributes:@{NSFileModificationDate: [NSDate date]}
         ofItemAtPath:@"/var/mobile/Library/Preferences/com.weishi.swapfix.plist" error:nil];
}

@interface SwapFixAppPicker : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@end

@implementation SwapFixAppPicker {
    UITableView *_table;
    UISearchBar *_search;
    NSArray<NSDictionary *> *_all;      // @{bid, name}
    NSArray<NSDictionary *> *_shown;
    NSMutableSet<NSString *> *_selected;
}

// Preferences 私有流程会调这些 selector；全部空实现兜底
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

    NSArray *saved = [APDefaults() arrayForKey:@"protect_bids"];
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
                NSString *bid = nil;
                NSString *name = nil;
                NSURL *url = nil;
                @try {
                    bid = [app valueForKey:@"bundleIdentifier"];
                    name = [app valueForKey:@"localizedName"];
                    url = [app valueForKey:@"bundleURL"];
                } @catch (NSException *e) {
                    (void)e;
                }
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

#pragma mark 搜索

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

#pragma mark 表格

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

    [APDefaults() setObject:_selected.allObjects forKey:@"protect_bids"];
    [APDefaults() synchronize];
    APTouchPrefs();

    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return @"勾选后，这些 App 退到后台时 jetsam 档位会被抬到 95：内存紧张时系统先杀别的 App，它们更容易活下来。前台 App 永远不受影响。";
}

@end
