#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <ServiceManagement/ServiceManagement.h>

// Where the token handed to a fetch came from. A rejection needs to know this to
// pick what to try next: a pasted token can fall through to the keychain login,
// a keychain token can be refreshed, and a just-refreshed one has nowhere left to go.
typedef NS_ENUM(NSInteger, ClaudeTokenSource) {
  ClaudeTokenSourcePasted,
  ClaudeTokenSourceKeychain,
  ClaudeTokenSourceRefreshed,
};

@interface AppDelegate : NSObject <NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler, NSMenuDelegate>
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSTimer *statusTimer;
@property(nonatomic, strong) WKWebView *claudeWebView;
@property(nonatomic, strong) NSWindow *claudeLoginWindow;
@property(nonatomic, assign) BOOL claudeWebViewPendingRead;
@property(nonatomic, assign) BOOL claudeAPIConnected;
// YES when the numbers on screen came from the claude.ai web reader, not the API.
@property(nonatomic, assign) BOOL claudeWebConnected;
// Last failure reason, shown in the menu so the dot isn't the only signal.
@property(nonatomic, copy) NSString *claudeStatusMessage;
// Why the last token refresh failed (HTTP code + server error, or a storage problem).
@property(nonatomic, copy) NSString *claudeRefreshDiag;
// YES once the server has rejected the pasted token. It is then skipped for the rest
// of this run so the app stops spending a doomed round-trip on it every cycle.
// Cleared only when the user edits the token from the menu.
@property(nonatomic, assign) BOOL pastedTokenRejected;
// Consecutive Claude failures, and the earliest time the next attempt may run.
@property(nonatomic, assign) NSInteger claudeFailureStreak;
@property(nonatomic, strong) NSDate *claudeRetryNotBefore;
// YES only while servicing a Refresh the user asked for. The periodic timer never
// opens the login window; only a user-initiated refresh may.
@property(nonatomic, assign) BOOL claudeRefreshUserInitiated;
// The claude.ai web reader keeps its own clock, separate from the API's backoff: a dead
// API login must not stop the page reader from running, and a logged-out page must not
// be reloaded every 3 minutes. claudeWebReadUserInitiated is captured when a read
// starts, because claudeRefreshUserInitiated is overwritten by every timer tick.
@property(nonatomic, strong) NSDate *claudeWebRetryNotBefore;
@property(nonatomic, strong) NSDate *claudeWebReadStartedAt;
@property(nonatomic, assign) BOOL claudeWebReadUserInitiated;
@property(nonatomic, assign) BOOL codexLogConnected;
@property(nonatomic, assign) BOOL hasUsage;
@property(nonatomic, assign) double sessionPercent;
@property(nonatomic, assign) double weeklyPercent;
// Claude reset moments. Stored as dates so the countdown is worked out when shown —
// a stored "Reset in HH:MM" string stayed frozen at its fetch-time value.
@property(nonatomic, strong) NSDate *claudeSessionResetAt;
@property(nonatomic, strong) NSDate *claudeWeeklyResetAt;
@property(nonatomic, assign) BOOL codexHasUsage;
@property(nonatomic, assign) double codexSessionPercent;
@property(nonatomic, assign) double codexWeeklyPercent;
@property(nonatomic, copy) NSString *codexSessionResetText;
@property(nonatomic, copy) NSString *codexWeeklyResetText;
@property(nonatomic, assign) NSInteger codexTotalTokens;
@property(nonatomic, assign) NSInteger codexLastTokens;
@property(nonatomic, assign) BOOL codexHasRateLimits;
// Whether each window actually reported a number. A missing window is not 0% —
// it is "unknown", and the two must not look the same on screen.
@property(nonatomic, assign) BOOL codexHasSession;
@property(nonatomic, assign) BOOL codexHasWeekly;
// Age of the newest Codex event. The desktop app writes no usage logs at all, so
// this quietly grows once someone stops using the CLI — worth saying out loud.
@property(nonatomic, assign) NSInteger codexAgeSeconds;
// When the Claude side last actually received fresh numbers (API or web reader).
// nil until the first success. A failed refresh leaves sessionPercent/weeklyPercent
// holding whatever they were last set to — this is the only thing that tells apart
// "current" from "stale but still on screen looking exactly the same".
@property(nonatomic, strong) NSDate *claudeLastSuccessAt;
@end

@implementation AppDelegate

// Codex usage is only ever as fresh as the newest CLI rollout log. The Codex desktop
// app writes none, so a user who switched to it sees numbers frozen at their last CLI
// run with nothing on screen admitting it. Past a day, say how old the data is.
- (void)addCodexStaleNoteToMenu:(NSMenu *)menu {
  if (self.codexAgeSeconds < 24 * 60 * 60) return;
  NSInteger days = self.codexAgeSeconds / (24 * 60 * 60);
  NSString *note = [NSString stringWithFormat:@"    ข้อมูลเก่า %ld วัน — Codex CLI ไม่ได้เขียนล็อกใหม่", (long)days];
  NSMenuItem *item = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
  item.attributedTitle = [[NSAttributedString alloc] initWithString:note
      attributes:@{NSFontAttributeName: [NSFont menuFontOfSize:[NSFont smallSystemFontSize]],
                   NSForegroundColorAttributeName: [NSColor secondaryLabelColor]}];
  item.enabled = NO;
}

- (NSAttributedString *)statusTitleWithLabel:(NSString *)label connected:(BOOL)connected {
  NSColor *dotColor = connected ? [NSColor systemGreenColor] : [NSColor systemRedColor];
  CGFloat menuFontSize = [NSFont systemFontSize];
  NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:label
      attributes:@{NSFontAttributeName: [NSFont menuFontOfSize:0]}];
  [attr appendAttributedString:[[NSAttributedString alloc] initWithString:@"  ●"
      attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:menuFontSize * 0.6],
                   NSForegroundColorAttributeName: dotColor,
                   NSBaselineOffsetAttributeName: @(menuFontSize * 0.15)}]];
  return attr;
}

// ── Claude fetch backoff ────────────────────────────────────────────────────
// The usage endpoint is polled every 3 minutes. Without backoff a stale login
// keeps hammering it — an expired token produced ~480 failed calls a day until
// the endpoint started answering 429. Each consecutive failure doubles the wait:
// 3, 6, 12, 24, 48 min, capped at 60.
static const NSTimeInterval kClaudeBaseInterval = 3 * 60;
static const NSTimeInterval kClaudeMaxBackoff = 60 * 60;
// Past this age, cached Claude numbers stop being drawn as if they were live. Wide
// enough to absorb a couple of ordinary poll misses, tight enough that a real outage
// (an expired token whose refresh keeps failing, say) is visible within the hour —
// this exact case sat unflagged for 2.7 days because nothing but a red dot buried in
// the dropdown ever changed, and the icon kept confidently drawing the last-known %.
static const NSTimeInterval kClaudeStaleThreshold = 15 * 60;

- (void)noteClaudeFailure:(NSString *)message retryAfter:(NSTimeInterval)retryAfter {
  self.claudeFailureStreak += 1;
  NSTimeInterval wait = kClaudeBaseInterval * pow(2.0, MIN(self.claudeFailureStreak - 1, 5));
  if (retryAfter > wait) wait = retryAfter;
  if (wait > kClaudeMaxBackoff) wait = kClaudeMaxBackoff;
  self.claudeRetryNotBefore = [NSDate dateWithTimeIntervalSinceNow:wait];
  [self reportClaudeSyncError:message];
}

- (void)noteClaudeSuccess {
  self.claudeFailureStreak = 0;
  self.claudeRetryNotBefore = nil;
  self.claudeStatusMessage = nil;
  self.claudeRefreshDiag = nil;
  self.claudeLastSuccessAt = [NSDate date];
  self.claudeWebRetryNotBefore = nil;
}

// A page read worked. Unlike noteClaudeSuccess this leaves the API's failure streak and
// backoff alone: the API login is still dead, and zeroing its backoff here would send a
// doomed token refresh to the server on every poll for as long as the page reader works.
- (void)noteClaudeWebSuccess {
  self.claudeWebRetryNotBefore = nil;
  self.claudeWebReadStartedAt = nil;
  self.claudeStatusMessage = nil;
  self.claudeLastSuccessAt = [NSDate date];
}

- (BOOL)claudeWebIsCoolingDown {
  return self.claudeWebRetryNotBefore != nil &&
         [self.claudeWebRetryNotBefore timeIntervalSinceNow] > 0;
}

// The page reader failed. A refresh the user asked for reports like any other Claude
// failure. A silent poll must not escalate the API's backoff (the API has its own
// streak) — it appends what the fallback hit to the API's reason, so the menu explains
// both halves instead of showing only the first.
- (void)noteClaudeWebFailure:(NSString *)message cooldown:(NSTimeInterval)cooldown {
  self.claudeWebConnected = NO;
  self.claudeWebReadStartedAt = nil;
  self.claudeWebRetryNotBefore = [NSDate dateWithTimeIntervalSinceNow:cooldown];
  if (self.claudeWebReadUserInitiated) {
    [self noteClaudeFailure:message retryAfter:0];
    return;
  }
  NSString *base = self.claudeStatusMessage ?: @"";
  if ([base containsString:message]) return;
  [self reportClaudeSyncError:base.length ? [NSString stringWithFormat:@"%@ · %@", base, message] : message];
}

// YES once the last successful Claude fetch is old enough that the numbers on
// screen should no longer be presented as current.
- (BOOL)claudeDataIsStale {
  if (!self.claudeLastSuccessAt) return self.hasUsage; // stale placeholder data, never fetched
  return -[self.claudeLastSuccessAt timeIntervalSinceNow] > kClaudeStaleThreshold;
}

- (NSString *)claudeDataAgeText {
  if (!self.claudeLastSuccessAt) return @"ยังไม่เคยดึงข้อมูลสำเร็จ";
  NSInteger seconds = (NSInteger)-[self.claudeLastSuccessAt timeIntervalSinceNow];
  if (seconds < 3600) return [NSString stringWithFormat:@"ค่าล่าสุดเมื่อ %ld นาทีก่อน", (long)(seconds / 60)];
  if (seconds < 86400) return [NSString stringWithFormat:@"ค่าล่าสุดเมื่อ %.1f ชั่วโมงก่อน", seconds / 3600.0];
  return [NSString stringWithFormat:@"ค่าล่าสุดเมื่อ %ld วันก่อน", (long)(seconds / 86400)];
}

// YES when a failure streak is still cooling down. A user-initiated Refresh
// ignores the cooldown; the timer respects it.
- (BOOL)claudeFetchIsCoolingDown {
  return self.claudeRetryNotBefore != nil &&
         [self.claudeRetryNotBefore timeIntervalSinceNow] > 0;
}

- (NSString *)claudeCooldownSuffix {
  if (![self claudeFetchIsCoolingDown]) return @"";
  NSInteger mins = (NSInteger)ceil([self.claudeRetryNotBefore timeIntervalSinceNow] / 60.0);
  return [NSString stringWithFormat:@" · ลองใหม่ใน %ld นาที", (long)mins];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
  WKUserContentController *contentController = [[WKUserContentController alloc] init];
  [contentController addScriptMessageHandler:self name:@"claudeUsage"];
  [contentController addScriptMessageHandler:self name:@"claudeAppUsage"];
  [contentController addScriptMessageHandler:self name:@"closeWindow"];
  configuration.userContentController = contentController;

  // Headless data layer: the webView runs app.js (mirror state + status calc)
  // but is never shown in a window. The UI lives entirely in the status-bar menu.
  self.webView = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 327, 220) configuration:configuration];
  self.webView.navigationDelegate = self;

  [self setupStatusItem];

  [self loadApp];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  return NO;
}

- (void)loadApp {
  NSString *resourcePath = [[NSBundle mainBundle] resourcePath];
  NSURL *appURL = [NSURL fileURLWithPath:[resourcePath stringByAppendingPathComponent:@"index.html"]];
  NSURL *directoryURL = [appURL URLByDeletingLastPathComponent];
  [self.webView loadFileURL:appURL allowingReadAccessToURL:directoryURL];
}

- (void)setupStatusItem {
  self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
  self.statusItem.button.image = nil;
  self.statusItem.button.imagePosition = NSNoImage;
  [self updateStatusIconWithClaudeSession:0 claudeWeekly:0 codexSession:0 codexWeekly:0];
  self.statusItem.button.toolTip = @"Token Monitor";

  // Permanent menu → opens on both left- and right-click. Rebuilt on each open so
  // the Usage section always shows current values.
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Token Monitor"];
  menu.delegate = self;
  self.statusItem.menu = menu;

  self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:5.0
                                                      target:self
                                                    selector:@selector(refreshStatusItem)
                                                    userInfo:nil
                                                     repeats:YES];
}

// Rebuild the menu contents right before it opens (NSMenuDelegate).
- (void)menuNeedsUpdate:(NSMenu *)menu {
  [menu removeAllItems];

  // ── Usage section ──
  NSMenuItem *usageHeader = [menu addItemWithTitle:@"Usage" action:nil keyEquivalent:@""];
  usageHeader.enabled = NO;
  if (self.hasUsage) {
    NSString *s = [NSString stringWithFormat:@"Claude 5h  %.0f%%   ·  %@", self.sessionPercent,
                   [self claudeSessionResetDisplay]];
    NSString *w = [NSString stringWithFormat:@"Claude 7d  %.0f%%   ·  Reset %@", self.weeklyPercent,
                   [self claudeWeeklyResetDisplay]];
    [menu addItemWithTitle:s action:nil keyEquivalent:@""].enabled = NO;
    [menu addItemWithTitle:w action:nil keyEquivalent:@""].enabled = NO;
  }
  if (self.hasUsage && self.codexHasUsage) {
    [menu addItem:[NSMenuItem separatorItem]];
  }
  if (self.codexHasUsage) {
    if (self.codexHasRateLimits) {
      NSString *s = [NSString stringWithFormat:@"Codex 5h   %.0f%%   ·  %@", self.codexSessionPercent,
             self.codexSessionResetText.length ? self.codexSessionResetText : @"Reset in 00:00"];
      NSString *w = [NSString stringWithFormat:@"Codex 7d   %.0f%%   ·  Reset %@", self.codexWeeklyPercent,
             self.codexWeeklyResetText.length ? self.codexWeeklyResetText : @"—"];
      [menu addItemWithTitle:s action:nil keyEquivalent:@""].enabled = NO;
      [menu addItemWithTitle:w action:nil keyEquivalent:@""].enabled = NO;
      [self addCodexStaleNoteToMenu:menu];
    } else {
      NSString *s = [NSString stringWithFormat:@"Codex last   %@ tokens",
                     [self formatTokenCount:self.codexLastTokens]];
      NSString *w = [NSString stringWithFormat:@"Codex total  %@ tokens",
                     [self formatTokenCount:self.codexTotalTokens]];
      [menu addItemWithTitle:s action:nil keyEquivalent:@""].enabled = NO;
      [menu addItemWithTitle:w action:nil keyEquivalent:@""].enabled = NO;
    }
  }
  if (!self.hasUsage && !self.codexHasUsage) {
    [menu addItemWithTitle:@"กำลังโหลด…" action:nil keyEquivalent:@""].enabled = NO;
  }

  [menu addItem:[NSMenuItem separatorItem]];

  // ── Connection status (small colored dot) ──
  // The label names the source the numbers actually came from: the API when it
  // answered, the claude.ai web reader when it was the fallback that worked.
  NSString *claudeLabel = self.claudeWebConnected && !self.claudeAPIConnected ? @"Claude web" : @"Claude API";
  BOOL claudeConnected = self.claudeAPIConnected || self.claudeWebConnected;
  NSMenuItem *claudeApiItem = [menu addItemWithTitle:@"" action:@selector(setOAuthTokenFromMenu:) keyEquivalent:@""];
  claudeApiItem.attributedTitle = [self statusTitleWithLabel:claudeLabel connected:claudeConnected];

  // A red dot alone doesn't say whether the token expired, the network failed,
  // or the endpoint rate-limited — so spell it out. A dead pasted token gets said
  // out loud too even though the dot is green: the keychain is quietly covering for
  // it, and the user is the only one who can clear the stale paste for good.
  NSString *detail = nil;
  if (!claudeConnected && self.claudeStatusMessage.length) {
    detail = [self.claudeStatusMessage stringByAppendingString:[self claudeCooldownSuffix]];
  } else if (self.pastedTokenRejected) {
    detail = @"token ที่วางไว้ใช้ไม่ผ่าน — กำลังใช้ keychain แทน (คลิกเพื่อล้างช่อง)";
  }
  if (detail) {
    NSMenuItem *reason = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    reason.attributedTitle = [[NSAttributedString alloc] initWithString:[@"    " stringByAppendingString:detail]
        attributes:@{NSFontAttributeName: [NSFont menuFontOfSize:[NSFont smallSystemFontSize]],
                     NSForegroundColorAttributeName: [NSColor secondaryLabelColor]}];
    reason.enabled = NO;
  }
  // Spell out how old the numbers are whenever they're stale — this is what the
  // icon's "?C" is warning about, and it stays here even after the dot goes red
  // (the dot alone was too easy to miss for 2.7 days last time).
  if (self.hasUsage && [self claudeDataIsStale]) {
    NSMenuItem *age = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    age.attributedTitle = [[NSAttributedString alloc] initWithString:[@"    " stringByAppendingString:[self claudeDataAgeText]]
        attributes:@{NSFontAttributeName: [NSFont menuFontOfSize:[NSFont smallSystemFontSize]],
                     NSForegroundColorAttributeName: [NSColor secondaryLabelColor]}];
    age.enabled = NO;
  }

  NSMenuItem *codexLogItem = [menu addItemWithTitle:@"" action:@selector(refreshFromMenu:) keyEquivalent:@""];
  codexLogItem.attributedTitle = [self statusTitleWithLabel:@"Codex logs" connected:self.codexLogConnected];

  [menu addItemWithTitle:@"Refresh" action:@selector(refreshFromMenu:) keyEquivalent:@"r"];

  [menu addItem:[NSMenuItem separatorItem]];
  BOOL launchAtLogin = [self isLaunchAtLoginEnabled];
  NSString *launchTitle = launchAtLogin ? @"✓ Launch at Login" : @"Launch at Login";
  [menu addItemWithTitle:launchTitle action:@selector(toggleLaunchAtLogin:) keyEquivalent:@""];

  [menu addItem:[NSMenuItem separatorItem]];
  [menu addItemWithTitle:[NSString stringWithFormat:@"About Token Monitor (v%@)", [self appVersion]]
                  action:@selector(showAboutFromMenu:) keyEquivalent:@""];
  [menu addItemWithTitle:@"Check for Updates…" action:@selector(checkForUpdatesFromMenu:) keyEquivalent:@""];
  [menu addItem:[NSMenuItem separatorItem]];
  [menu addItemWithTitle:@"Quit" action:@selector(quitFromMenu:) keyEquivalent:@"q"];
}

- (void)refreshFromMenu:(id)sender {
  // An explicit Refresh clears any cooldown and may open the login window.
  self.claudeFailureStreak = 0;
  self.claudeRetryNotBefore = nil;
  [self readClaudeDesktopUsageUserInitiated:YES];
  [self readCodexUsageFromLogs];
}

- (NSString *)appVersion {
  return [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
}

- (void)showAboutFromMenu:(id)sender {
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Token Monitor";
  alert.informativeText = [NSString stringWithFormat:@"เวอร์ชัน %@\n\nแสดงการใช้งาน Claude (session + weekly) บน menu bar แบบเรียลไทม์\n\nhttps://github.com/pippono9g-cloud/token-monitor", [self appVersion]];
  if (alert.icon == nil) alert.icon = [NSApp applicationIconImage];
  [alert addButtonWithTitle:@"OK"];
  [alert addButtonWithTitle:@"เปิดหน้า GitHub"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([alert runModal] == NSAlertSecondButtonReturn) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/pippono9g-cloud/token-monitor"]];
  }
}

- (void)checkForUpdatesFromMenu:(id)sender {
  NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/pippono9g-cloud/token-monitor/releases/latest"];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
  [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
  [req setValue:@"TokenMonitor" forHTTPHeaderField:@"User-Agent"];
  NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    NSString *latest = nil;
    if (data) {
      NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if ([j isKindOfClass:[NSDictionary class]] && [j[@"tag_name"] isKindOfClass:[NSString class]]) {
        latest = [j[@"tag_name"] hasPrefix:@"v"] ? [j[@"tag_name"] substringFromIndex:1] : j[@"tag_name"];
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [self presentUpdateResult:latest];
    });
  }];
  [task resume];
}

// Compares dotted numeric versions. Returns YES if `latest` is newer than the running app.
- (BOOL)version:(NSString *)latest isNewerThan:(NSString *)current {
  return [latest compare:current options:NSNumericSearch] == NSOrderedDescending;
}

- (void)presentUpdateResult:(NSString *)latest {
  NSAlert *alert = [[NSAlert alloc] init];
  [NSApp activateIgnoringOtherApps:YES];
  if (latest.length == 0) {
    alert.messageText = @"เช็กอัปเดตไม่สำเร็จ";
    alert.informativeText = @"เชื่อมต่อ GitHub ไม่ได้ ลองใหม่อีกครั้งภายหลัง";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
    return;
  }
  if ([self version:latest isNewerThan:[self appVersion]]) {
    alert.messageText = [NSString stringWithFormat:@"มีเวอร์ชันใหม่: v%@", latest];
    alert.informativeText = [NSString stringWithFormat:@"คุณกำลังใช้ v%@\nเปิดหน้าดาวน์โหลดเลยไหม?", [self appVersion]];
    [alert addButtonWithTitle:@"เปิดหน้าดาวน์โหลด"];
    [alert addButtonWithTitle:@"ภายหลัง"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
      [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/pippono9g-cloud/token-monitor/releases/latest"]];
    }
  } else {
    alert.messageText = @"เป็นเวอร์ชันล่าสุดแล้ว";
    alert.informativeText = [NSString stringWithFormat:@"v%@ เป็นเวอร์ชันใหม่ที่สุด", [self appVersion]];
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
  }
}

- (BOOL)isLaunchAtLoginEnabled {
  if (@available(macOS 13.0, *)) {
    return [SMAppService mainAppService].status == SMAppServiceStatusEnabled;
  }
  return NO;
}

- (void)toggleLaunchAtLogin:(id)sender {
  if (@available(macOS 13.0, *)) {
    NSError *error = nil;
    if ([self isLaunchAtLoginEnabled]) {
      [[SMAppService mainAppService] unregisterAndReturnError:&error];
    } else {
      [[SMAppService mainAppService] registerAndReturnError:&error];
    }
    if (error) {
      NSAlert *alert = [[NSAlert alloc] init];
      alert.messageText = @"Launch at Login";
      alert.informativeText = error.localizedDescription ?: @"เปลี่ยนการตั้งค่าไม่สำเร็จ";
      [alert addButtonWithTitle:@"OK"];
      [NSApp activateIgnoringOtherApps:YES];
      [alert runModal];
    }
  }
}

- (void)quitFromMenu:(id)sender {
  [NSApp terminate:nil];
}

// A page load that never reaches didFinish (offline, DNS, timeout) used to leave the
// read pending with nothing reported. -999 is just a newer load cancelling this one.
- (void)claudeWebViewLoadFailed:(NSError *)error {
  if (error.code == NSURLErrorCancelled || !self.claudeWebViewPendingRead) return;
  self.claudeWebViewPendingRead = NO;
  [self noteClaudeWebFailure:[NSString stringWithFormat:@"โหลดหน้า claude.ai ไม่ได้: %@",
                              error.localizedDescription ?: @"unknown error"]
                    cooldown:kClaudeBaseInterval];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
  if (webView == self.claudeWebView) [self claudeWebViewLoadFailed:error];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
  if (webView == self.claudeWebView) [self claudeWebViewLoadFailed:error];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
  if (webView == self.claudeWebView) {
    [self handleClaudeWebViewDidLoad];
    return;
  }
  // Main webView finished loading — auto-fetch Claude and Codex usage.
  [self refreshStatusItem];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [self readClaudeDesktopUsage];
    [self readCodexUsageFromLogs];
  });
  // Schedule auto-refresh every 3 minutes.
  [NSTimer scheduledTimerWithTimeInterval:3 * 60
                                   target:self
                                 selector:@selector(autoRefreshUsage)
                                 userInfo:nil
                                  repeats:YES];
}

// Periodic auto-refresh: Codex always; Claude through the API token path, and when the
// API is failing or sitting out a backoff, through the claude.ai page reader — silently,
// never opening the login window. Before this the timer had no fallback at all: a dead
// API login left the numbers frozen until someone pressed Refresh by hand.
- (void)autoRefreshUsage {
  [self readCodexUsageFromLogs];
  self.claudeRefreshUserInitiated = NO;
  if ([self claudeFetchIsCoolingDown]) {
    if (!self.claudeAPIConnected) [self fallBackToWebUsage];
    return;
  }
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    ClaudeTokenSource source = ClaudeTokenSourceKeychain;
    NSString *token = [self freshOAuthTokenWithSource:&source];
    if (token.length > 0) {
      [self fetchUsageWithToken:token source:source];
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.claudeAPIConnected = NO;
        [self noteClaudeFailure:[self withRefreshDiag:@"ไม่มี token ที่ใช้ได้ (หมดอายุหรือยังไม่ล็อกอิน) — รัน  claude auth login"]
                     retryAfter:0];
        [self fallBackToWebUsage];
      });
    }
  });
}

- (NSString *)formatTokenCount:(NSInteger)tokens {
  tokens = MAX((NSInteger)0, tokens);
  if (tokens >= 1000000) return [NSString stringWithFormat:@"%.1fM", tokens / 1000000.0];
  if (tokens >= 1000)    return [NSString stringWithFormat:@"%.0fK", tokens / 1000.0];
  return [NSString stringWithFormat:@"%ld", (long)tokens];
}

- (void)readCodexUsageFromLogs {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSString *script =
      @"import json, pathlib, time, datetime\n"
       "latest=None\n"
       "latest_with_limits=None\n"
       "root=pathlib.Path.home()/'.codex'/'sessions'\n"
       "for p in root.rglob('*.jsonl'):\n"
       "    try:\n"
       "        with p.open(encoding='utf-8') as f:\n"
       "            for line in f:\n"
       "                if '\"type\":\"token_count\"' not in line:\n"
       "                    continue\n"
       "                obj=json.loads(line)\n"
       "                if obj.get('type')!='event_msg' or obj.get('payload',{}).get('type')!='token_count':\n"
       "                    continue\n"
       "                ts=obj.get('timestamp','')\n"
       "                if latest is None or ts > latest[0]:\n"
       "                    latest=(ts,obj)\n"
       "                rl=obj['payload'].get('rate_limits') or {}\n"
       "                if rl.get('primary') is not None or rl.get('secondary') is not None:\n"
       "                    if latest_with_limits is None or ts > latest_with_limits[0]:\n"
       "                        latest_with_limits=(ts,obj)\n"
       "    except Exception:\n"
       "        pass\n"
       "if latest_with_limits is None and latest is None:\n"
       "    raise SystemExit('no Codex token_count events found')\n"
       "ts,obj=(latest_with_limits or latest)\n"
       "payload=obj['payload']\n"
       "rl=payload.get('rate_limits') or {}\n"
       "primary_raw=rl.get('primary')\n"
       "secondary_raw=rl.get('secondary')\n"
       // Which bucket is which is decided by window_minutes, never by position.
       // Codex used to send primary=5h + secondary=7d; from CLI 0.144 it sends a
       // single primary=7d and no secondary. Trusting the position put a 7-day
       // number in the 5-hour row and pinned the 7-day row to a permanent 0%.
       "def bucket_kind(b):\n"
       "    if not b: return None\n"
       "    w=b.get('window_minutes')\n"
       "    if not w: return None\n"
       "    return 'session' if w<=360 else 'weekly'\n"
       "primary={}\n"
       "secondary={}\n"
       "for b in (primary_raw, secondary_raw):\n"
       "    k=bucket_kind(b)\n"
       "    if k=='session' and not primary: primary=b\n"
       "    elif k=='weekly' and not secondary: secondary=b\n"
       "info=payload.get('info') or {}\n"
       "ttu=info.get('total_token_usage') or {}\n"
       "ltu=info.get('last_token_usage') or {}\n"
       "def weekday_time(epoch):\n"
       "    if not epoch: return ''\n"
       "    return datetime.datetime.fromtimestamp(epoch).strftime('%a %-I:%M %p')\n"
       "def reset_in(epoch):\n"
       "    if not epoch: return ''\n"
       "    seconds=max(0,int(epoch-time.time()))\n"
       "    h=seconds//3600\n"
       "    m=(seconds-h*3600)//60\n"
       "    return f'Reset in {h:02d}:{m:02d}'\n"
       // A window whose resets_at has already passed says nothing about current
       // usage — the counter rolled over while nobody was reading. Report that as
       // "no data" rather than 0%: 0% claims the quota is untouched, which is a
       // different (and possibly wrong) statement.
       "session_resets_at=primary.get('resets_at')\n"
       "has_session=bool(primary) and not (session_resets_at and float(session_resets_at)<time.time())\n"
       "session_pct=float(primary.get('used_percent') or 0) if has_session else 0.0\n"
       "if not has_session: session_resets_at=None\n"
       "weekly_resets_at=secondary.get('resets_at')\n"
       "has_weekly=bool(secondary) and not (weekly_resets_at and float(weekly_resets_at)<time.time())\n"
       "weekly_pct=float(secondary.get('used_percent') or 0) if has_weekly else 0.0\n"
       "if not has_weekly: weekly_resets_at=None\n"
       "try:\n"
       "    age=time.time()-datetime.datetime.strptime(ts,'%Y-%m-%dT%H:%M:%S.%fZ').replace(tzinfo=datetime.timezone.utc).timestamp()\n"
       "except Exception:\n"
       "    age=0\n"
       "out={\n"
       "  'sessionPercent': session_pct,\n"
       "  'weeklyPercent': weekly_pct,\n"
       "  'hasSession': has_session,\n"
       "  'hasWeekly': has_weekly,\n"
       "  'ageSeconds': int(max(0,age)),\n"
       "  'sessionReset': reset_in(session_resets_at),\n"
       "  'weeklyReset': weekday_time(weekly_resets_at),\n"
       "  'planType': (rl.get('plan_type') or 'codex').title(),\n"
       "  'timestamp': ts,\n"
       "  'totalTokens': int(ttu.get('total_tokens') or 0),\n"
       "  'lastTokens': int(ltu.get('total_tokens') or 0),\n"
       "  'hasRateLimits': primary_raw is not None or secondary_raw is not None,\n"
       "}\n"
       "print(json.dumps(out))\n";

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/usr/bin/python3";
    task.arguments = @[@"-c", script];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = [NSPipe pipe];
    @try { [task launch]; } @catch (NSException *e) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.codexLogConnected = NO;
        [self reportClaudeSyncError:@"Could not start Codex usage reader."];
      });
      return;
    }
    NSData *data = [[outPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0 || data.length == 0) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.codexLogConnected = NO;
        [self reportClaudeSyncError:@"Could not read Codex usage logs."];
      });
      return;
    }
    NSDictionary *usage = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![usage isKindOfClass:[NSDictionary class]]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.codexLogConnected = NO;
        [self reportClaudeSyncError:@"Could not parse Codex usage logs."];
      });
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      self.codexHasUsage = YES;
      self.codexSessionPercent = [usage[@"sessionPercent"] doubleValue];
      self.codexWeeklyPercent = [usage[@"weeklyPercent"] doubleValue];
      self.codexSessionResetText = usage[@"sessionReset"] ?: @"";
      self.codexWeeklyResetText = usage[@"weeklyReset"] ?: @"";
      self.codexTotalTokens = [usage[@"totalTokens"] integerValue];
      self.codexLastTokens = [usage[@"lastTokens"] integerValue];
      self.codexHasRateLimits = [usage[@"hasRateLimits"] boolValue];
      self.codexHasSession = [usage[@"hasSession"] boolValue];
      self.codexHasWeekly = [usage[@"hasWeekly"] boolValue];
      self.codexAgeSeconds = [usage[@"ageSeconds"] integerValue];
      self.codexLogConnected = YES;
      [self updateStatusIconWithClaudeSession:self.sessionPercent
                                 claudeWeekly:self.weeklyPercent
                                 codexSession:self.codexSessionPercent
                                  codexWeekly:self.codexWeeklyPercent];
      if (self.codexHasRateLimits) {
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"Claude 5h %.1f%% · 7d %.1f%%\nCodex 5h %.1f%% · 7d %.1f%%\n100%% = limit reached",
                                          self.sessionPercent, self.weeklyPercent,
                                          self.codexSessionPercent, self.codexWeeklyPercent];
      } else {
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"Claude 5h %.1f%% · 7d %.1f%%\nCodex last %@ · total %@",
                                          self.sessionPercent, self.weeklyPercent,
                                          [self formatTokenCount:self.codexLastTokens],
                                          [self formatTokenCount:self.codexTotalTokens]];
      }
    });
  });
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
  if ([message.name isEqualToString:@"closeWindow"]) {
    [NSApp terminate:nil];
    return;
  }

  if ([message.name isEqualToString:@"claudeAppUsage"]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self readClaudeDesktopUsage];
    });
    return;
  }

  if (![message.name isEqualToString:@"claudeUsage"] || ![message.body isKindOfClass:[NSDictionary class]]) {
    return;
  }

  NSDictionary *body = (NSDictionary *)message.body;
  NSString *apiKey = body[@"apiKey"];
  NSString *startIso = body[@"startIso"];
  NSString *endIso = body[@"endIso"];

  if (apiKey.length == 0 || startIso.length == 0 || endIso.length == 0) {
    [self reportClaudeSyncError:@"Missing Claude API sync settings."];
    return;
  }

  [self fetchClaudeUsageWithAPIKey:apiKey startIso:startIso endIso:endIso];
}

// Reads the full credentials blob Claude Code keeps in the login keychain (includes claudeAiOauth).
- (NSDictionary *)keychainBlob {
  NSTask *task = [[NSTask alloc] init];
  task.launchPath = @"/usr/bin/security";
  task.arguments = @[@"find-generic-password", @"-s", @"Claude Code-credentials", @"-w"];
  NSPipe *outPipe = [NSPipe pipe];
  task.standardOutput = outPipe;
  task.standardError = [NSPipe pipe];
  @try { [task launch]; } @catch (NSException *e) { return nil; }
  NSData *data = [[outPipe fileHandleForReading] readDataToEndOfFile];
  [task waitUntilExit];
  if (task.terminationStatus != 0 || data.length == 0) return nil;
  NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [j isKindOfClass:[NSDictionary class]] ? j : nil;
}

// Runs /usr/bin/security and returns stdout. *status gets the exit code (-1 if it never ran).
- (NSData *)runSecurity:(NSArray<NSString *> *)args status:(int *)status {
  NSTask *t = [[NSTask alloc] init];
  t.launchPath = @"/usr/bin/security";
  t.arguments = args;
  NSPipe *out = [NSPipe pipe];
  t.standardOutput = out;
  t.standardError = [NSPipe pipe];
  @try { [t launch]; } @catch (NSException *e) { if (status) *status = -1; return nil; }
  NSData *d = [[out fileHandleForReading] readDataToEndOfFile];
  [t waitUntilExit];
  if (status) *status = t.terminationStatus;
  return d;
}

// The app's own copy of the rotated login, in a keychain item this app created itself
// (so reading and updating it never raises a prompt, unlike Claude Code's item).
//
// Why it exists: the refresh_token is single-use. Once the server has answered a
// refresh, the refresh_token still sitting in Claude Code's keychain item is dead. If
// writing the new pair back to that item then fails (ACL, locked keychain, a prompt
// nobody saw), the only live copy is the one in memory, and the next restart finds a
// dead login — the login "expires" and only `claude auth login` brings it back. Keeping
// our own copy means a failed write-back no longer loses the rotated tokens.
static NSString *const kOwnCredService = @"TokenMonitor-claude-oauth";

- (NSDictionary *)ownCredentials {
  int st = -1;
  NSData *d = [self runSecurity:@[@"find-generic-password", @"-s", kOwnCredService, @"-w"] status:&st];
  if (st != 0 || d.length == 0) return nil;
  NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
  return [j isKindOfClass:[NSDictionary class]] ? j : nil;
}

- (BOOL)saveOwnCredentials:(NSDictionary *)oauth {
  NSData *d = [NSJSONSerialization dataWithJSONObject:oauth options:0 error:nil];
  if (!d) return NO;
  NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
  int st = -1;
  [self runSecurity:@[@"add-generic-password", @"-U", @"-s", kOwnCredService,
                      @"-a", NSUserName(), @"-w", s] status:&st];
  return st == 0;
}

// Last reason a refresh failed, so the menu can say more than "refresh ไม่สำเร็จ".
// Set from background threads; always assigned on the main queue.
- (void)setRefreshDiag:(NSString *)diag {
  dispatch_async(dispatch_get_main_queue(), ^{ self.claudeRefreshDiag = diag; });
}

- (NSString *)withRefreshDiag:(NSString *)message {
  return self.claudeRefreshDiag.length
      ? [message stringByAppendingFormat:@" [%@]", self.claudeRefreshDiag] : message;
}

// The claudeAiOauth sub-dict. Token carries the user:profile scope the usage endpoint needs.
// Two copies can exist — Claude Code's keychain item and the app's own — and the one that
// expires later is the one that was refreshed or logged in most recently, so use that.
- (NSDictionary *)claudeCredentials {
  NSDictionary *kc = [self keychainBlob][@"claudeAiOauth"];
  if (![kc isKindOfClass:[NSDictionary class]]) kc = nil;
  NSDictionary *own = [self ownCredentials];
  if (!own) return kc;
  if (!kc) return own;
  return [own[@"expiresAt"] doubleValue] > [kc[@"expiresAt"] doubleValue] ? own : kc;
}

// Refreshes the access token via the OAuth refresh-token grant, then stores the rotated
// credentials: first in the app's own keychain item (so they cannot be lost), then back
// in Claude Code's item so the CLI keeps working with the same login.
// Returns the new access token, or @"" on failure. Background-only (blocks).
- (NSString *)refreshAccessTokenWritingBack {
  NSMutableDictionary *oauth = [[self claudeCredentials] mutableCopy];
  NSString *rt = oauth[@"refreshToken"];
  if (![rt isKindOfClass:[NSString class]] || rt.length == 0) {
    [self setRefreshDiag:@"ไม่มี refresh token"];
    return @"";
  }

  NSDictionary *payload = @{@"grant_type": @"refresh_token",
                            @"refresh_token": rt,
                            @"client_id": @"9d1c250a-e61b-44d9-88ed-5944d1962f5e"};
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://platform.claude.com/v1/oauth/token"]
                                                    cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                timeoutInterval:20];
  req.HTTPMethod = @"POST";
  [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [req setValue:@"claude-code/2.0.1 (external, cli)" forHTTPHeaderField:@"User-Agent"];
  req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

  __block NSData *respData = nil;
  __block NSInteger code = 0;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
    respData = d;
    code = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
    dispatch_semaphore_signal(sem);
  }] resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)));

  NSDictionary *data = respData.length
      ? [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil] : nil;
  if (![data isKindOfClass:[NSDictionary class]]) data = nil;
  NSString *at = data[@"access_token"];
  if (code != 200 || ![at isKindOfClass:[NSString class]] || at.length == 0) {
    // Say why: "invalid_grant" means the refresh_token was already spent (another
    // process rotated it) and only a fresh login helps; code 0 means no answer at all.
    NSString *err = [data[@"error"] isKindOfClass:[NSString class]] ? data[@"error"] : @"";
    [self setRefreshDiag:code == 0 ? @"refresh: ไม่มีคำตอบจากเซิร์ฟเวอร์"
                                   : [NSString stringWithFormat:@"refresh: HTTP %ld %@", (long)code, err]];
    return @"";
  }

  oauth[@"accessToken"] = at;
  if ([data[@"refresh_token"] isKindOfClass:[NSString class]]) oauth[@"refreshToken"] = data[@"refresh_token"];
  double expiresIn = [data[@"expires_in"] doubleValue];
  if (expiresIn <= 0) expiresIn = 3600;
  oauth[@"expiresAt"] = @((long long)(([[NSDate date] timeIntervalSince1970] + expiresIn) * 1000.0));

  // The server has now rotated the refresh_token: from here the old pair is dead, so the
  // new one must be saved somewhere before anything else can fail.
  BOOL ownSaved = [self saveOwnCredentials:oauth];

  NSMutableDictionary *blob = [[self keychainBlob] mutableCopy];
  BOOL ccSaved = NO;
  if (blob) { // never write a blob built from nothing: it would drop Claude Code's other fields
    blob[@"claudeAiOauth"] = oauth;
    NSData *blobData = [NSJSONSerialization dataWithJSONObject:blob options:0 error:nil];
    NSString *blobStr = blobData ? [[NSString alloc] initWithData:blobData encoding:NSUTF8StringEncoding] : nil;
    if (blobStr) {
      int st = -1;
      [self runSecurity:@[@"add-generic-password", @"-U", @"-s", @"Claude Code-credentials",
                          @"-a", NSUserName(), @"-w", blobStr] status:&st];
      ccSaved = (st == 0);
    }
  }
  if (!ownSaved && !ccSaved) {
    [self setRefreshDiag:@"refresh สำเร็จแต่บันทึก token ไม่ได้ทั้งสองที่"];
  } else {
    [self setRefreshDiag:nil];
  }
  return at;
}

// Background-only: returns a fresh access token, refreshing (and writing back to the keychain)
// when the token is within 5 minutes of expiry. Falls back to a pasted token.
// A token the user pasted by hand (claude setup-token). Explicit, so it is tried first
// — but only until the server rejects it; after that it is dead weight for this run.
- (NSString *)pastedOAuthToken {
  if (self.pastedTokenRejected) return @"";
  NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:@"claudeOAuthToken"];
  return [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

// Background-only (may block on the keychain and on a refresh round-trip): the token
// from the Claude Code login, refreshed and written back when within 5 minutes of
// expiry. @"" when there is no usable keychain login.
- (NSString *)keychainOAuthToken {
  NSDictionary *creds = [self claudeCredentials];
  if (!creds) return @"";
  double expMs = [creds[@"expiresAt"] doubleValue];
  double nowMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
  if (expMs > 0 && (expMs - nowMs) < 5 * 60 * 1000) {
    NSString *refreshed = [self refreshAccessTokenWritingBack];
    if (refreshed.length > 0) return refreshed;
    // Our refresh_token may have lost a race with another process (e.g. the
    // claude CLI) that rotated it first — its write already landed in the
    // keychain. Re-read once before declaring failure.
    NSDictionary *retryCreds = [self claudeCredentials];
    double retryExpMs = [retryCreds[@"expiresAt"] doubleValue];
    if (retryExpMs - nowMs >= 5 * 60 * 1000) {
      NSString *t = retryCreds[@"accessToken"];
      if ([t isKindOfClass:[NSString class]] && t.length > 0) return t;
    }
    return @"";
  }
  NSString *t = creds[@"accessToken"];
  return ([t isKindOfClass:[NSString class]] && [t length] > 0) ? t : @"";
}

// Background-only: returns a usable access token, or @"" when there is none, and
// reports through outSource where it came from so a rejection can fall through to
// the next candidate. Preference is pasted-then-keychain, but preference is all it
// is: neither source may shadow the other permanently. Getting this wrong in either
// direction has already cost a red dot once — a stale keychain login used to hide a
// pasted token, then a stale pasted token hid a perfectly good keychain login.
- (NSString *)freshOAuthTokenWithSource:(ClaudeTokenSource *)outSource {
  NSString *pasted = [self pastedOAuthToken];
  if (pasted.length > 0) {
    if (outSource) *outSource = ClaudeTokenSourcePasted;
    return pasted;
  }
  if (outSource) *outSource = ClaudeTokenSourceKeychain;
  return [self keychainOAuthToken];
}

- (void)setOAuthTokenFromMenu:(id)sender {
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"ตั้งค่า Claude API เรียลไทม์";
  alert.informativeText = @"แนะนำ: ติดตั้ง Claude Code แล้วรัน  claude auth login  ใน Terminal\nแอปจะอ่าน token สดจาก keychain ให้เองอัตโนมัติ (auto-refresh ไม่หมดอายุ)\n\nหรือถ้าต้องการใส่ token เอง ให้รัน  claude setup-token  แล้ววางด้านล่าง\n(หมายเหตุ: setup-token อาจขาด scope user:profile ทำให้ดู usage ไม่ได้)\n\nเว้นว่าง = ใช้วิธีอ่านจากหน้าเว็บ";
  NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 380, 24)];
  field.placeholderString = @"sk-ant-oat01-…";
  // Prefill only with what the user pasted before — never with the keychain token.
  // Showing it would put a live credential on screen, and re-saving it would freeze
  // a copy into UserDefaults that no longer auto-refreshes.
  field.stringValue = [self pastedOAuthToken];
  alert.accessoryView = field;
  [alert addButtonWithTitle:@"บันทึก"];
  [alert addButtonWithTitle:@"ยกเลิก"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    NSString *t = [field.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length > 0) {
      [[NSUserDefaults standardUserDefaults] setObject:t forKey:@"claudeOAuthToken"];
    } else {
      [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"claudeOAuthToken"];
    }
    // The user just set a token by hand — treat the retry as theirs, cooldown and all,
    // and give the pasted slot another chance now that its contents changed.
    self.claudeFailureStreak = 0;
    self.claudeRetryNotBefore = nil;
    self.pastedTokenRejected = NO;
    [self readClaudeDesktopUsageUserInitiated:YES];
  }
}

- (void)readClaudeDesktopUsage {
  [self readClaudeDesktopUsageUserInitiated:NO];
}

- (void)readClaudeDesktopUsageUserInitiated:(BOOL)userInitiated {
  self.claudeRefreshUserInitiated = userInitiated;
  // Resolve (and possibly refresh) the OAuth token off the main thread.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    ClaudeTokenSource source = ClaudeTokenSourceKeychain;
    NSString *token = [self freshOAuthTokenWithSource:&source];
    if (token.length > 0) {
      [self fetchUsageWithToken:token source:source];
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.claudeAPIConnected = NO;
        [self noteClaudeFailure:[self withRefreshDiag:@"ไม่มี token ที่ใช้ได้ (หมดอายุหรือยังไม่ล็อกอิน) — รัน  claude auth login"]
                     retryAfter:0];
        [self fallBackToWebUsage];
      });
    }
  });
}

// The web reader is the fallback when the API path is dead: it drives a WKWebView whose
// cookie jar is the app's own (not Safari's or Chrome's), so it only works if the user
// logged in inside this app's window. A refresh the user asked for may open that login
// window; the timer reads silently and backs off for a while when the page says "log in",
// so it neither steals focus nor reloads a logged-out page every 3 minutes.
//
// Every caller reports its own failure with noteClaudeFailure *before* reaching
// here — this used to also call noteClaudeFailure on the not-user-initiated path,
// which silently doubled the failure streak (and overwrote the specific reason
// with a generic one) on every single cycle, escalating backoff twice as fast as
// intended and hiding the real diagnostic behind a vaguer message.
- (void)fallBackToWebUsage {
  BOOL user = self.claudeRefreshUserInitiated;
  if (!user) {
    if ([self claudeWebIsCoolingDown]) return;
    // One read at a time: a poll must not cancel a load that is still rendering.
    if (self.claudeWebReadStartedAt && -[self.claudeWebReadStartedAt timeIntervalSinceNow] < 60) return;
  }
  [self readClaudeDesktopWebUsageUserInitiated:user];
}

- (void)readClaudeDesktopWebUsageUserInitiated:(BOOL)userInitiated {
  self.claudeAPIConnected = NO;
  self.claudeWebReadUserInitiated = userInitiated;
  self.claudeWebReadStartedAt = [NSDate date];
  if (!self.claudeWebView) {
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
    self.claudeWebView = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 960, 700) configuration:config];
    self.claudeWebView.navigationDelegate = self;
  }
  self.claudeWebViewPendingRead = YES;
  NSURL *url = [NSURL URLWithString:@"https://claude.ai/settings/usage"];
  NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
  [self.claudeWebView loadRequest:req];
}

- (void)handleClaudeWebViewDidLoad {
  NSString *urlStr = self.claudeWebView.URL.absoluteString ?: @"";

  BOOL isLoginPage = [urlStr containsString:@"/login"] || [urlStr containsString:@"/auth"] ||
      [urlStr containsString:@"/sign-in"] || [urlStr containsString:@"/signup"] ||
      [urlStr isEqualToString:@"https://claude.ai/"] || [urlStr isEqualToString:@"https://claude.ai"];
  if (isLoginPage) {
    self.claudeWebViewPendingRead = NO;
    [self showClaudeLoginWindow];
    [self noteClaudeWebFailure:@"ต้องล็อกอิน claude.ai ในหน้าต่างของแอป (คุกกี้ของเบราว์เซอร์ใช้ร่วมกันไม่ได้)"
                      cooldown:30 * 60];
    return;
  }

  if (!self.claudeWebViewPendingRead) return;

  [self scheduleClaudeExtractWithRetry:0];
}

- (void)scheduleClaudeExtractWithRetry:(NSInteger)attempt {
  NSArray *delays = @[@2.5, @4.0, @6.0, @9.0];
  if (attempt >= (NSInteger)delays.count) return;
  double delay = [delays[attempt] doubleValue];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (!self.claudeWebViewPendingRead && attempt == 0) return;
    void (^finish)(NSDictionary *) = ^(NSDictionary *usage) {
      if (usage) {
        self.claudeWebViewPendingRead = NO;
        self.claudeWebConnected = YES;
        [self noteClaudeWebSuccess];
        [self.claudeLoginWindow orderOut:nil];
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:usage options:0 error:nil];
        NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        NSString *script = [NSString stringWithFormat:@"window.applyClaudeAppUsage(%@);", json];
        [self.webView evaluateJavaScript:script completionHandler:^(id r, NSError *e) {
          if (!e) [self refreshStatusItem];
        }];
      } else if (attempt + 1 < (NSInteger)delays.count) {
        [self scheduleClaudeExtractWithRetry:attempt + 1];
      } else {
        // Every retry is spent — stop, back off, and say why.
        self.claudeWebViewPendingRead = NO;
        [self showClaudeLoginWindow];
        [self noteClaudeWebFailure:@"อ่านค่าจากหน้า claude.ai ไม่ได้ — ล็อกอินในหน้าต่างนี้แล้วกด Refresh"
                          cooldown:10 * 60];
      }
    };
    // The usage page's own JSON carries exact resets_at times; its visible wording does not.
    NSString *apiJS =
        @"const get = async p => { const r = await fetch(p); if (!r.ok) throw new Error(r.status); return r.json(); };"
         "let org = (document.cookie.match(/(?:^|; )lastActiveOrg=([^;]+)/) || [])[1];"
         "if (!org) { const all = await get('/api/organizations');"
         "  org = (all.find(o => (o.capabilities || []).includes('chat')) || all[0]).uuid; }"
         "return JSON.stringify(await get('/api/organizations/' + org + '/usage'));";
    [self.claudeWebView callAsyncJavaScript:apiJS arguments:nil inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld completionHandler:^(id result, NSError *error) {
      NSData *data = [result isKindOfClass:[NSString class]] ? [result dataUsingEncoding:NSUTF8StringEncoding] : nil;
      NSDictionary *j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
      if ([j isKindOfClass:[NSDictionary class]] &&
          ([j[@"five_hour"] isKindOfClass:[NSDictionary class]] || [j[@"seven_day"] isKindOfClass:[NSDictionary class]])) {
        finish([self applyClaudeUsageJSON:j]);
        return;
      }
      [self.claudeWebView evaluateJavaScript:@"document.body ? document.body.innerText : ''" completionHandler:^(id text, NSError *textError) {
        // A JS error is just another failed attempt: returning here would leave the
        // read pending forever with no retry and no reported failure.
        finish((!textError && [text isKindOfClass:[NSString class]]) ? [self parseClaudeUsageFromText:text] : nil);
      }];
    }];
  });
}

- (void)showClaudeLoginWindow {
  // Never steal focus on a background poll — only when the user asked to refresh.
  if (!self.claudeWebReadUserInitiated) return;
  if (!self.claudeLoginWindow) {
    self.claudeLoginWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 700)
                                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                                           backing:NSBackingStoreBuffered
                                                             defer:NO];
    self.claudeLoginWindow.releasedWhenClosed = NO;
    [self.claudeLoginWindow setTitle:@"Log in to Claude"];
    [self.claudeLoginWindow setContentView:self.claudeWebView];
    [self.claudeLoginWindow center];
    [self.claudeLoginWindow setMinSize:NSMakeSize(480, 500)];
  }
  [NSApp activateIgnoringOtherApps:YES];
  [self.claudeLoginWindow makeKeyAndOrderFront:nil];
}

- (NSDictionary *)parseClaudeUsageFromText:(NSString *)text {
  // Try "X% used" first, then fallback to "X% of" or "X%\n"
  NSArray *patterns = @[
    @"(\\d{1,3})\\s*%\\s*used",
    @"(\\d{1,3})\\s*%\\s*of",
    @"(\\d{1,3})%"
  ];
  NSArray<NSTextCheckingResult *> *matches = nil;
  for (NSString *pattern in patterns) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:nil];
    matches = [re matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    if (matches.count >= 2) break;
  }
  if (matches.count < 2) return nil;

  NSInteger sessionPercent = [[text substringWithRange:[matches[0] rangeAtIndex:1]] integerValue];
  NSInteger weeklyPercent = [[text substringWithRange:[matches[1] rangeAtIndex:1]] integerValue];
  self.claudeSessionResetAt = nil;
  self.claudeWeeklyResetAt = nil;

  // "Resets in 3 hr 36 min" or "Resets in 45 min" or "Resets in 2 hr"
  NSRegularExpression *inRe = [NSRegularExpression regularExpressionWithPattern:@"Resets in (?:(\\d+)\\s*hr)?\\s*(?:(\\d+)\\s*min)?" options:0 error:nil];
  NSTextCheckingResult *in = [inRe firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
  if (in) {
    NSInteger h = [in rangeAtIndex:1].length ? [[text substringWithRange:[in rangeAtIndex:1]] integerValue] : 0;
    NSInteger m = [in rangeAtIndex:2].length ? [[text substringWithRange:[in rangeAtIndex:2]] integerValue] : 0;
    if (h || m) self.claudeSessionResetAt = [NSDate dateWithTimeIntervalSinceNow:h * 3600 + m * 60];
  }

  // "Resets Fri 12:59 AM"
  NSRegularExpression *atRe = [NSRegularExpression regularExpressionWithPattern:@"Resets\\s+(Sun|Mon|Tue|Wed|Thu|Fri|Sat)\\s+(\\d{1,2}):(\\d{2})\\s+([AP])M" options:0 error:nil];
  NSTextCheckingResult *at = [atRe firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
  if (at) {
    NSDateComponents *c = [[NSDateComponents alloc] init];
    c.weekday = [@[@"Sun", @"Mon", @"Tue", @"Wed", @"Thu", @"Fri", @"Sat"] indexOfObject:[text substringWithRange:[at rangeAtIndex:1]]] + 1;
    c.hour = [[text substringWithRange:[at rangeAtIndex:2]] integerValue] % 12 +
             ([[text substringWithRange:[at rangeAtIndex:4]] isEqualToString:@"P"] ? 12 : 0);
    c.minute = [[text substringWithRange:[at rangeAtIndex:3]] integerValue];
    self.claudeWeeklyResetAt = [[NSCalendar currentCalendar] nextDateAfterDate:[NSDate date] matchingComponents:c options:NSCalendarMatchNextTime];
  }

  return @{@"sessionPercent": @(sessionPercent), @"weeklyPercent": @(weeklyPercent),
           @"weeklyReset": [self weekdayTimeStringFor:self.claudeWeeklyResetAt],
           @"sessionReset": [self countdownStringTo:self.claudeSessionResetAt]};
}


- (NSDate *)dateFromISOString:(id)iso {
  if (![iso isKindOfClass:[NSString class]] || [iso length] == 0) return nil;
  NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\.\\d+" options:0 error:nil];
  NSString *clean = [re stringByReplacingMatchesInString:iso options:0 range:NSMakeRange(0, [iso length]) withTemplate:@""];
  NSISO8601DateFormatter *f = [[NSISO8601DateFormatter alloc] init];
  return [f dateFromString:clean];
}

- (NSString *)countdownStringTo:(NSDate *)date {
  if (!date) return @"";
  NSTimeInterval s = [date timeIntervalSinceNow];
  if (s < 0) s = 0;
  NSInteger h = (NSInteger)(s / 3600);
  NSInteger m = (NSInteger)((s - h * 3600) / 60);
  return [NSString stringWithFormat:@"Reset in %02ld:%02ld", (long)h, (long)m];
}

- (NSString *)weekdayTimeStringFor:(NSDate *)date {
  if (!date) return @"";
  // The API reports e.g. 17:59:59.9 for an 18:00 reset — round to the minute.
  date = [NSDate dateWithTimeIntervalSinceReferenceDate:round(date.timeIntervalSinceReferenceDate / 60) * 60];
  NSDateFormatter *f = [[NSDateFormatter alloc] init];
  f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];
  f.dateFormat = @"EEE h:mm a";
  return [f stringFromDate:date];
}

- (NSString *)claudeSessionResetDisplay {
  return self.claudeSessionResetAt ? [self countdownStringTo:self.claudeSessionResetAt] : @"Reset —";
}

- (NSString *)claudeWeeklyResetDisplay {
  return self.claudeWeeklyResetAt ? [self weekdayTimeStringFor:self.claudeWeeklyResetAt] : @"—";
}

// Shared by the OAuth API and the claude.ai page reader, which return the same shape.
// Main thread only.
- (NSDictionary *)applyClaudeUsageJSON:(NSDictionary *)j {
  NSDictionary *five = [j[@"five_hour"] isKindOfClass:[NSDictionary class]] ? j[@"five_hour"] : nil;
  NSDictionary *seven = [j[@"seven_day"] isKindOfClass:[NSDictionary class]] ? j[@"seven_day"] : nil;
  self.claudeSessionResetAt = [self dateFromISOString:five[@"resets_at"]];
  self.claudeWeeklyResetAt = [self dateFromISOString:seven[@"resets_at"]];
  // utilization can be JSON null on an idle window.
  double session = [five[@"utilization"] isKindOfClass:[NSNumber class]] ? [five[@"utilization"] doubleValue] : 0;
  double weekly = [seven[@"utilization"] isKindOfClass:[NSNumber class]] ? [seven[@"utilization"] doubleValue] : 0;
  return @{@"sessionPercent": @(session), @"weeklyPercent": @(weekly),
           @"sessionReset": [self countdownStringTo:self.claudeSessionResetAt],
           @"weeklyReset": [self weekdayTimeStringFor:self.claudeWeeklyResetAt]};
}

// The server has turned down the token we just used. Move to the next candidate:
// pasted → keychain → refreshed → give up (web reader). `reason` is what the user
// sees if nothing is left. Safe to call from any thread.
- (void)claudeTokenRejectedFromSource:(ClaudeTokenSource)source reason:(NSString *)reason {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSString *next = @"";
    ClaudeTokenSource nextSource = ClaudeTokenSourceKeychain;
    if (source == ClaudeTokenSourcePasted) {
      // Retire the pasted token for this run so the next cycle goes straight to
      // the keychain instead of paying for this rejection again every 3 minutes.
      self.pastedTokenRejected = YES;
      next = [self keychainOAuthToken];
      nextSource = ClaudeTokenSourceKeychain;
    } else if (source == ClaudeTokenSourceKeychain) {
      next = [self refreshAccessTokenWritingBack];
      nextSource = ClaudeTokenSourceRefreshed;
    }
    if (next.length > 0) {
      [self fetchUsageWithToken:next source:nextSource];
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      self.claudeAPIConnected = NO;
      // Evaluated here, after the refresh attempt above has recorded why it failed.
      [self noteClaudeFailure:[self withRefreshDiag:reason] retryAfter:0];
      [self fallBackToWebUsage];
    });
  });
}

- (void)fetchUsageWithToken:(NSString *)token source:(ClaudeTokenSource)source {
  NSURL *url = [NSURL URLWithString:@"https://api.anthropic.com/api/oauth/usage"];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
  req.HTTPMethod = @"GET";
  [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
  [req setValue:@"oauth-2025-04-20" forHTTPHeaderField:@"anthropic-beta"];
  [req setValue:@"claude-code/2.0.1 (external, cli)" forHTTPHeaderField:@"User-Agent"];
  [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

  NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    if (error) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.claudeAPIConnected = NO;
        [self noteClaudeFailure:[NSString stringWithFormat:@"เชื่อมต่อ API ไม่ได้: %@",
                                 error.localizedDescription ?: @"unknown error"]
                     retryAfter:0];
      });
      return;
    }
    if (http.statusCode == 401 || http.statusCode == 403) {
      // 401/403 = this token is rejected. Walk to the next candidate before giving up.
      [self claudeTokenRejectedFromSource:source
                                   reason:@"Token หมดอายุและ refresh ไม่สำเร็จ — รัน  claude auth login"];
      return;
    }
    if (http.statusCode == 429) {
      // A 429 is per-token, not per-account: a dead pasted token gets throttled while
      // the keychain login answers 200. So treat it as a rejection worth falling
      // through on — and only back off once there is nothing better left to try.
      if (source == ClaudeTokenSourcePasted) {
        [self claudeTokenRejectedFromSource:source reason:@"API ถูก rate-limit ชั่วคราว"];
        return;
      }
      // Honour Retry-After when the server sends one; otherwise plain backoff.
      NSString *ra = [http valueForHTTPHeaderField:@"retry-after"];
      dispatch_async(dispatch_get_main_queue(), ^{
        self.claudeAPIConnected = NO;
        [self noteClaudeFailure:@"API ถูก rate-limit ชั่วคราว" retryAfter:ra.doubleValue];
      });
      return;
    }
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:(data ?: [NSData data]) options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self.claudeAPIConnected = NO;
        [self noteClaudeFailure:[NSString stringWithFormat:@"API ตอบกลับผิดรูปแบบ (HTTP %ld)",
                                 (long)http.statusCode]
                     retryAfter:0];
        [self fallBackToWebUsage];
      });
      return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
      NSDictionary *usage = [self applyClaudeUsageJSON:j];
      NSData *jsonData = [NSJSONSerialization dataWithJSONObject:usage options:0 error:nil];
      NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
      self.claudeAPIConnected = YES;
      self.claudeWebConnected = NO;
      [self noteClaudeSuccess];
      self.hasUsage = YES;
      self.sessionPercent = [usage[@"sessionPercent"] doubleValue];
      self.weeklyPercent = [usage[@"weeklyPercent"] doubleValue];
      [self updateStatusIconWithClaudeSession:self.sessionPercent
                                 claudeWeekly:self.weeklyPercent
                                 codexSession:self.codexSessionPercent
                                  codexWeekly:self.codexWeeklyPercent];
      [self.claudeLoginWindow orderOut:nil];
      NSString *script = [NSString stringWithFormat:@"window.applyClaudeAppUsage(%@);", json];
      [self.webView evaluateJavaScript:script completionHandler:^(id r, NSError *e) {
        if (!e) [self refreshStatusItem];
      }];
    });
  }];
  [task resume];
}

- (void)fetchClaudeUsageWithAPIKey:(NSString *)apiKey startIso:(NSString *)startIso endIso:(NSString *)endIso {
  NSURLComponents *components = [NSURLComponents componentsWithString:@"https://api.anthropic.com/v1/organizations/usage_report/messages"];
  components.queryItems = @[
    [NSURLQueryItem queryItemWithName:@"starting_at" value:startIso],
    [NSURLQueryItem queryItemWithName:@"ending_at" value:endIso],
    [NSURLQueryItem queryItemWithName:@"bucket_width" value:@"1d"]
  ];

  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:components.URL];
  request.HTTPMethod = @"GET";
  [request setValue:apiKey forHTTPHeaderField:@"x-api-key"];
  [request setValue:@"2023-06-01" forHTTPHeaderField:@"anthropic-version"];

  NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    if (error) {
      self.claudeAPIConnected = NO;
      [self reportClaudeSyncError:[NSString stringWithFormat:@"Claude sync failed: %@", error.localizedDescription]];
      return;
    }

    NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
    if (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300) {
      self.claudeAPIConnected = NO;
      NSString *message = [NSString stringWithFormat:@"Claude API returned %ld.", (long)httpResponse.statusCode];
      [self reportClaudeSyncError:message];
      return;
    }

    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (json.length == 0) {
      self.claudeAPIConnected = NO;
      [self reportClaudeSyncError:@"Claude API returned an empty response."];
      return;
    }

    NSString *script = [NSString stringWithFormat:@"window.importClaudeUsage(window.extractClaudeUsageEntries(%@), { message: 'Imported from Anthropic usage API.' });", json];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.webView evaluateJavaScript:script completionHandler:^(id result, NSError *scriptError) {
        if (scriptError) {
          self.claudeAPIConnected = NO;
          [self reportClaudeSyncError:[NSString stringWithFormat:@"Claude import failed: %@", scriptError.localizedDescription]];
        } else {
          self.claudeAPIConnected = YES;
          [self refreshStatusItem];
        }
      }];
    });
  }];
  [task resume];
}

- (void)reportClaudeSyncError:(NSString *)message {
  // Keep the reason on the delegate too — the webView this posts into is headless,
  // so the menu is the only place the user can actually read it.
  self.claudeStatusMessage = message ?: @"Claude sync failed.";
  NSData *data = [NSJSONSerialization dataWithJSONObject:@[message ?: @"Claude sync failed."] options:0 error:nil];
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"[\"Claude sync failed.\"]";
  NSString *script = [NSString stringWithFormat:@"window.reportClaudeSyncError(%@[0]);", json];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.webView evaluateJavaScript:script completionHandler:nil];
  });
}

- (void)refreshStatusItem {
  NSString *script = @"JSON.stringify(window.TokenMonitorStatus ? window.TokenMonitorStatus() : null)";
  [self.webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
    if (error || ![result isKindOfClass:[NSString class]]) {
      return;
    }

    NSData *data = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) {
      return;
    }

    NSDictionary *status = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![status isKindOfClass:[NSDictionary class]]) {
      return;
    }

    double dailyPercent = [status[@"dailyPercent"] doubleValue];
    double weeklyPercent = [status[@"weeklyPercent"] doubleValue];

    dispatch_async(dispatch_get_main_queue(), ^{
      [self updateStatusIconWithDailyPercent:dailyPercent weeklyPercent:weeklyPercent];
      NSString *sessionResetDisplay = [self claudeSessionResetDisplay];
      NSString *weeklyReset = [self claudeWeeklyResetDisplay];
      // Cache for the in-menu Usage section.
      self.hasUsage = YES;
      self.sessionPercent = dailyPercent;
      self.weeklyPercent = weeklyPercent;
      [self updateStatusIconWithClaudeSession:self.sessionPercent
                                 claudeWeekly:self.weeklyPercent
                                 codexSession:self.codexSessionPercent
                                  codexWeekly:self.codexWeeklyPercent];
      if (self.codexHasRateLimits) {
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"Claude 5h %.1f%% · %@\nClaude 7d %.1f%% · Reset %@\nCodex 5h %.1f%% · %@\nCodex 7d %.1f%% · Reset %@\n100%% = limit reached",
                                          self.sessionPercent,
                                          sessionResetDisplay,
                                          self.weeklyPercent,
                                          weeklyReset,
                                          self.codexSessionPercent,
                                          self.codexSessionResetText.length ? self.codexSessionResetText : @"Reset in 00:00",
                                          self.codexWeeklyPercent,
                                          self.codexWeeklyResetText.length ? self.codexWeeklyResetText : @"—"];
      } else if (self.codexHasUsage) {
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"Claude 5h %.1f%% · %@\nClaude 7d %.1f%% · Reset %@\nCodex last %@ · total %@",
                                          self.sessionPercent,
                                          sessionResetDisplay,
                                          self.weeklyPercent,
                                          weeklyReset,
                                          [self formatTokenCount:self.codexLastTokens],
                                          [self formatTokenCount:self.codexTotalTokens]];
      } else {
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"Claude 5h %.1f%% · %@\nClaude 7d %.1f%% · Reset %@",
                                          self.sessionPercent,
                                          sessionResetDisplay,
                                          self.weeklyPercent,
                                          weeklyReset];
      }
    });
  }];
}

- (void)updateStatusIconWithClaudeSession:(double)claudeSession
                             claudeWeekly:(double)claudeWeekly
                             codexSession:(double)codexSession
                              codexWeekly:(double)codexWeekly {
  NSInteger cs = (NSInteger)round(fmin(100.0, fmax(0.0, claudeSession)));
  NSInteger cw = (NSInteger)round(fmin(100.0, fmax(0.0, claudeWeekly)));
  NSInteger xs = (NSInteger)round(fmin(100.0, fmax(0.0, codexSession)));
  NSInteger xw = (NSInteger)round(fmin(100.0, fmax(0.0, codexWeekly)));

  // Layout: S | xx%C  xx%X
  //         W | xx%C  xx%X
  NSString *lblS = @"S", *lblW = @"W";
  // "?C" once the Claude numbers are stale (see kClaudeStaleThreshold) — this is the
  // one indicator visible without opening the menu, and it used to not exist: a token
  // stuck failing to refresh left the last-known % on screen for days looking exactly
  // like a live reading, with only a dot inside the closed dropdown ever changing.
  BOOL claudeStale = [self claudeDataIsStale];
  NSString *cTop = claudeStale ? @"?C" : [NSString stringWithFormat:@"%ld%%C", (long)cs];
  NSString *cBot = claudeStale ? @"?C" : [NSString stringWithFormat:@"%ld%%C", (long)cw];
  // No number yet for that window (e.g. Codex never used) reads as 0%X, same as
  // an actual zero reading — the user wants "not used" to show as 0, not a dash.
  NSString *xTop = [NSString stringWithFormat:@"%ld%%X", (long)xs];
  NSString *xBot = [NSString stringWithFormat:@"%ld%%X", (long)xw];

  NSFont *font = [NSFont monospacedDigitSystemFontOfSize:6.4 weight:NSFontWeightSemibold];
  NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor blackColor]};

  NSSize lblSzS = [lblS sizeWithAttributes:attrs], lblSzW = [lblW sizeWithAttributes:attrs];
  NSSize cTopSz = [cTop sizeWithAttributes:attrs], cBotSz = [cBot sizeWithAttributes:attrs];
  NSSize xTopSz = [xTop sizeWithAttributes:attrs], xBotSz = [xBot sizeWithAttributes:attrs];

  CGFloat lblW_  = fmax(lblSzS.width, lblSzW.width);
  CGFloat cColW  = fmax(cTopSz.width, cBotSz.width);   // right-align %C values in this column
  CGFloat xColW  = fmax(xTopSz.width, xBotSz.width);   // right-align %X values in this column
  CGFloat lineH  = fmax(fmax(cTopSz.height, cBotSz.height), fmax(xTopSz.height, xBotSz.height));

  CGFloat padX = 1.0, padTop = 1.5, padBottom = 0.5;
  CGFloat gap = 2.0, divW = 1.0, colGap = 3.0;

  // X positions
  CGFloat divX    = padX + lblW_ + gap + divW / 2.0;
  CGFloat cStartX = padX + lblW_ + gap + divW + gap;   // left edge of C column
  CGFloat xStartX = cStartX + cColW + colGap;           // left edge of X column

  CGFloat imgW = ceil(xStartX + xColW + padX);
  CGFloat imgH = ceil(lineH * 2 + padTop + padBottom);

  NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(imgW, imgH)];
  [img lockFocus];
  CGFloat topY = imgH - padTop - lineH;
  CGFloat botY = padBottom;

  // S / W labels
  [lblS drawAtPoint:NSMakePoint(padX, topY) withAttributes:attrs];
  [lblW drawAtPoint:NSMakePoint(padX, botY) withAttributes:attrs];

  // %C column — right-aligned
  [cTop drawAtPoint:NSMakePoint(cStartX + cColW - cTopSz.width, topY) withAttributes:attrs];
  [cBot drawAtPoint:NSMakePoint(cStartX + cColW - cBotSz.width, botY) withAttributes:attrs];

  // %X column — right-aligned so the trailing X letter stays in the same position
  [xTop drawAtPoint:NSMakePoint(xStartX + xColW - xTopSz.width, topY) withAttributes:attrs];
  [xBot drawAtPoint:NSMakePoint(xStartX + xColW - xBotSz.width, botY) withAttributes:attrs];

  // Vertical divider spanning both rows
  CGFloat descent    = -font.descender;
  CGFloat capHeight  = font.capHeight;
  CGFloat divBottom  = botY + descent;
  CGFloat divTop     = topY + descent + capHeight + 1.0;
  NSBezierPath *div  = [NSBezierPath bezierPath];
  div.lineWidth = divW;
  [[NSColor blackColor] setStroke];
  [div moveToPoint:NSMakePoint(divX, divBottom)];
  [div lineToPoint:NSMakePoint(divX, divTop)];
  [div stroke];

  [img unlockFocus];
  img.template = YES;

  self.statusItem.button.image = img;
  self.statusItem.button.imagePosition = NSImageOnly;
  self.statusItem.button.title = @"";
}

- (void)updateDockIconWithDailyPercent:(double)dailyPercent weeklyPercent:(double)weeklyPercent {
  CGFloat size = 512;
  NSImage *icon = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
  [icon lockFocus];

  // Background: dark rounded square
  NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, 0, size, size)
                                                     xRadius:size * 0.22
                                                     yRadius:size * 0.22];
  [[NSColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:1.0] setFill];
  [bg fill];

  // Claude logo: 4 elongated petals at 0°, 45°, 90°, 135°
  CGFloat cx = size / 2;
  CGFloat cy = size * 0.60;
  CGFloat petalLen = size * 0.28;
  CGFloat petalW = size * 0.065;
  [[NSColor whiteColor] setFill];
  for (int i = 0; i < 4; i++) {
    CGFloat angle = i * M_PI / 4.0;
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:cx yBy:cy];
    [t rotateByRadians:angle];
    NSBezierPath *petal = [NSBezierPath bezierPath];
    [petal moveToPoint:NSMakePoint(0, petalLen)];
    [petal curveToPoint:NSMakePoint(0, -petalLen)
         controlPoint1:NSMakePoint(petalW, petalLen * 0.4)
         controlPoint2:NSMakePoint(petalW, -petalLen * 0.4)];
    [petal curveToPoint:NSMakePoint(0, petalLen)
         controlPoint1:NSMakePoint(-petalW, -petalLen * 0.4)
         controlPoint2:NSMakePoint(-petalW, petalLen * 0.4)];
    [petal closePath];
    NSBezierPath *transformed = [NSBezierPath bezierPath];
    [transformed appendBezierPath:petal];
    NSAffineTransform *apply = [NSAffineTransform transform];
    [apply translateXBy:cx yBy:cy];
    [apply rotateByRadians:angle];
    NSBezierPath *final = [apply transformBezierPath:petal];
    [final fill];
  }

  // Percentage text below sparkle
  NSString *percentText = [NSString stringWithFormat:@"%d%%", (int)round(dailyPercent)];
  NSFont *percentFont = [NSFont systemFontOfSize:size * 0.16 weight:NSFontWeightSemibold];
  NSDictionary *percentAttrs = @{
    NSFontAttributeName: percentFont,
    NSForegroundColorAttributeName: [NSColor colorWithWhite:0.75 alpha:1.0]
  };
  NSAttributedString *percentStr = [[NSAttributedString alloc] initWithString:percentText attributes:percentAttrs];
  CGSize percentSize = [percentStr size];
  [percentStr drawAtPoint:NSMakePoint((size - percentSize.width) / 2, size * 0.14)];

  [icon unlockFocus];
  [NSApp setApplicationIconImage:icon];
}

- (void)updateStatusIconWithDailyPercent:(double)dailyPercent weeklyPercent:(double)weeklyPercent {
  NSInteger s = (NSInteger)round(fmin(100.0, fmax(0.0, dailyPercent)));
  NSInteger w = (NSInteger)round(fmin(100.0, fmax(0.0, weeklyPercent)));
  NSString *lbl1 = @"S", *lbl2 = @"W";
  NSString *val1 = [NSString stringWithFormat:@"%ld%%", (long)s];
  NSString *val2 = [NSString stringWithFormat:@"%ld%%", (long)w];

  NSFont *font = [NSFont monospacedDigitSystemFontOfSize:6.5 weight:NSFontWeightSemibold];
  NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor blackColor]};
  NSSize lblSz1 = [lbl1 sizeWithAttributes:attrs], lblSz2 = [lbl2 sizeWithAttributes:attrs];
  NSSize valSz1 = [val1 sizeWithAttributes:attrs], valSz2 = [val2 sizeWithAttributes:attrs];
  CGFloat lblW = fmax(lblSz1.width, lblSz2.width);
  CGFloat valW = fmax(valSz1.width, valSz2.width);
  CGFloat lineH = fmax(lblSz1.height, lblSz2.height);

  CGFloat padX = 1.0, padTop = 1.5, padBottom = 0.5, gap = 2.0, dividerW = 1.0;
  CGFloat imgW = ceil(padX + lblW + gap + dividerW + gap + valW + padX);
  CGFloat imgH = ceil(lineH * 2 + padTop + padBottom);

  NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(imgW, imgH)];
  [img lockFocus];

  CGFloat topY = imgH - padTop - lineH;     // baseline-origin of the top line
  CGFloat botY = padBottom;                  // baseline-origin of the bottom line
  CGFloat valX = padX + lblW + gap + dividerW + gap;

  // Labels (left column) and values (right column), each line aligned
  [lbl1 drawAtPoint:NSMakePoint(padX, topY) withAttributes:attrs];
  [lbl2 drawAtPoint:NSMakePoint(padX, botY) withAttributes:attrs];
  [val1 drawAtPoint:NSMakePoint(valX, topY) withAttributes:attrs];
  [val2 drawAtPoint:NSMakePoint(valX, botY) withAttributes:attrs];

  // One continuous vertical divider matching the glyph extents:
  // from the baseline of the bottom line up to the cap-top of the top line.
  CGFloat descent = -font.descender;          // distance from line-box bottom up to baseline
  CGFloat capHeight = font.capHeight;
  CGFloat dividerBottom = botY + descent;     // baseline of "W"/value row (digits sit here)
  CGFloat dividerTop = topY + descent + capHeight + 1.0;  // cap-top of "S"/value row (+ small nudge)
  CGFloat divX = padX + lblW + gap + dividerW / 2.0;
  NSBezierPath *divider = [NSBezierPath bezierPath];
  divider.lineWidth = dividerW;
  [[NSColor blackColor] setStroke];
  [divider moveToPoint:NSMakePoint(divX, dividerBottom)];
  [divider lineToPoint:NSMakePoint(divX, dividerTop)];
  [divider stroke];

  [img unlockFocus];
  img.template = YES;  // let the menu bar tint it (white in dark mode, black in light)

  self.statusItem.button.image = img;
  self.statusItem.button.imagePosition = NSImageOnly;
  self.statusItem.button.title = @"";
}

- (NSImage *)batteryImageWithDailyPercent:(double)dailyPercent weeklyPercent:(double)weeklyPercent {
  NSInteger dailyBlocks = (NSInteger)round(fmin(100.0, fmax(0.0, dailyPercent)) / 20.0);
  NSInteger weeklyBlocks = (NSInteger)round(fmin(100.0, fmax(0.0, weeklyPercent)) / 20.0);

  NSFont *font = [NSFont monospacedSystemFontOfSize:7.5 weight:NSFontWeightMedium];
  NSColor *solidColor = [NSColor labelColor];
  NSColor *emptyColor = [NSColor tertiaryLabelColor];
  NSDictionary *labelAttrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: solidColor};

  NSAttributedString *dLabel = [[NSAttributedString alloc] initWithString:@"S " attributes:labelAttrs];
  NSAttributedString *wLabel = [[NSAttributedString alloc] initWithString:@"W " attributes:labelAttrs];

  NSMutableAttributedString *dailyLine = [[NSMutableAttributedString alloc] initWithAttributedString:dLabel];
  NSMutableAttributedString *weeklyLine = [[NSMutableAttributedString alloc] initWithAttributedString:wLabel];

  for (NSInteger i = 0; i < 5; i++) {
    NSColor *c = (i < dailyBlocks) ? solidColor : emptyColor;
    NSAttributedString *ch = [[NSAttributedString alloc] initWithString:@"▌"
      attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: c}];
    [dailyLine appendAttributedString:ch];
  }
  for (NSInteger i = 0; i < 5; i++) {
    NSColor *c = (i < weeklyBlocks) ? solidColor : emptyColor;
    NSAttributedString *ch = [[NSAttributedString alloc] initWithString:@"▌"
      attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: c}];
    [weeklyLine appendAttributedString:ch];
  }

  CGSize lineSize = [dailyLine size];
  CGFloat w = lineSize.width + 4;
  CGFloat h = lineSize.height * 2 + 2;

  NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
  [image lockFocus];
  [dailyLine drawAtPoint:NSMakePoint(2, lineSize.height + 1)];
  [weeklyLine drawAtPoint:NSMakePoint(2, 1)];
  [image unlockFocus];
  image.template = NO;
  return image;
}

@end

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    AppDelegate *delegate = [[AppDelegate alloc] init];
    [app setDelegate:delegate];
    // Menu-bar utility: live in the status bar only, not the Dock or Cmd-Tab.
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [app run];
  }
  return 0;
}
