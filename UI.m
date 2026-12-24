// UI.m - PasteTextField, ViewController and AppDelegate.
#import "Common.h"
#import "ForwardEngine.h"
#import "UI.h"

#pragma mark - PasteTextField

@interface PasteTextField : UITextField
@end

@implementation PasteTextField

// iOS strips Paste from the edit menu in secure fields; explicitly re-enable long-press paste.
// There is no dedicated paste button: long-press -> 粘贴 is the only paste affordance.
- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(paste:)) {
        return [UIPasteboard generalPasteboard].string.length > 0;
    }
    if (action == @selector(cut:) || action == @selector(copy:)) {
        return self.text.length > 0 && !self.secureTextEntry;
    }
    return [super canPerformAction:action withSender:sender];
}

@end

#pragma mark - ViewController

@interface ViewController : UIViewController <UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISwitch *otpSwitch;
@property (nonatomic, strong) UISwitch *smsOnlySwitch;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *testButton;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UISegmentedControl *pushplusChannelControl;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, strong) NSMutableArray<UITextField *> *configFields;
@property (nonatomic, strong) NSMutableArray<NSString *> *configFieldKeys;
@property (nonatomic, strong) NSMutableArray<UISwitch *> *configSwitches;
@property (nonatomic, strong) NSMutableArray<NSString *> *configSwitchKeys;
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = @"短信转发";
    self.configFields = [NSMutableArray array];
    self.configFieldKeys = [NSMutableArray array];
    self.configSwitches = [NSMutableArray array];
    self.configSwitchKeys = [NSMutableArray array];

    [self buildUI];
    [self loadConfigIntoUI];

    ForwardEngine *engine = [ForwardEngine shared];
    __weak typeof(self) weakSelf = self;
    engine.onUpdate = ^{ [weakSelf refreshUI]; };
    [engine checkDatabase];
    [self refreshUI];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification object:nil];
    if (engine.savedRunning) {
        // resume listening automatically if it had been left running before the app was closed
        [engine startHelperWithError:NULL];
        [self refreshUI];
    }
    self.uiTimer = [NSTimer timerWithTimeInterval:1.2 target:self selector:@selector(refreshUI) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.uiTimer forMode:NSRunLoopCommonModes];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];
}

- (void)appDidBecomeActive {
    ForwardEngine *e = [ForwardEngine shared];
    if (e.savedRunning && ![e isHelperRunning] && !e.running) {
        [e startHelperWithError:NULL];
    }
    [self refreshUI];
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

// Never let the background tap steal touches from editable fields or controls.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    while (v) {
        if ([v isKindOfClass:[UIControl class]] || [v isKindOfClass:[UITextView class]]) return NO;
        v = v.superview;
    }
    return YES;
}

#pragma mark UI construction

- (UILabel *)makeLabel:(NSString *)text font:(UIFont *)font color:(UIColor *)color {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = font;
    l.textColor = color;
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

- (UIView *)cardWithContentView:(UIView *)content {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 12;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    ]];
    return card;
}

- (UITextField *)makeFieldWithPlaceholder:(NSString *)ph secure:(BOOL)secure keyboard:(UIKeyboardType)kb {
    PasteTextField *f = [[PasteTextField alloc] init];
    f.borderStyle = UITextBorderStyleRoundedRect;
    f.font = [UIFont systemFontOfSize:14];
    f.placeholder = ph;
    f.secureTextEntry = secure;
    f.keyboardType = kb;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.returnKeyType = UIReturnKeyDone;
    f.clearButtonMode = UITextFieldViewModeWhileEditing;
    f.delegate = self;
    [f.heightAnchor constraintEqualToConstant:40].active = YES;
    return f;
}

- (UITextField *)fieldForConfigKey:(NSString *)key placeholder:(NSString *)ph secure:(BOOL)secure keyboard:(UIKeyboardType)kb {
    UITextField *f = [self makeFieldWithPlaceholder:ph secure:secure keyboard:kb];
    [self.configFields addObject:f];
    [self.configFieldKeys addObject:key];
    return f;
}

- (UISwitch *)switchForConfigKey:(NSString *)key {
    UISwitch *sw = [[UISwitch alloc] init];
    [sw addTarget:self action:@selector(configChanged) forControlEvents:UIControlEventValueChanged];
    [self.configSwitches addObject:sw];
    [self.configSwitchKeys addObject:key];
    return sw;
}

// Channel card: header (title + description + enable switch), keyword-routing field, then fields.
- (UIView *)channelCardTitle:(NSString *)title desc:(NSString *)desc
                   enableKey:(NSString *)enKey keywordKey:(NSString *)kwKey
                  fieldSpecs:(NSArray<NSArray *> *)specs extraViews:(NSArray<UIView *> *)extraViews {
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;

    UIView *header = [[UIView alloc] init];
    UILabel *t = [self makeLabel:title font:[UIFont boldSystemFontOfSize:15] color:[UIColor labelColor]];
    UILabel *d = [self makeLabel:desc font:[UIFont systemFontOfSize:11] color:[UIColor secondaryLabelColor]];
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[ t, d ]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    UISwitch *sw = [self switchForConfigKey:enKey];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:labels];
    [header addSubview:sw];
    [NSLayoutConstraint activateConstraints:@[
        [labels.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [labels.topAnchor constraintEqualToAnchor:header.topAnchor],
        [labels.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
        [labels.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-8],
        [sw.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
    ]];
    [stack addArrangedSubview:header];

    UITextField *kw = [self fieldForConfigKey:kwKey
                                  placeholder:@"关键词路由（可选）：多个用逗号/分号分隔，留空 = 全部转发"
                                       secure:NO keyboard:UIKeyboardTypeDefault];
    [stack addArrangedSubview:kw];

    for (NSArray *spec in specs) {
        NSString *key = spec[0];
        NSString *ph = spec[1];
        BOOL secure = [spec[2] boolValue];
        UIKeyboardType kb = (UIKeyboardType)[spec[3] integerValue];
        UITextField *f = [self fieldForConfigKey:key placeholder:ph secure:secure keyboard:kb];
        [stack addArrangedSubview:f];
    }
    for (UIView *extra in extraViews) {
        [stack addArrangedSubview:extra];
    }
    return [self cardWithContentView:stack];
}

- (UIView *)pushplusChannelRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 4;
    UILabel *l = [self makeLabel:@"PushPlus 发送渠道（需先在 pushplus 个人中心绑定对应渠道）"
                             font:[UIFont systemFontOfSize:12] color:[UIColor secondaryLabelColor]];
    self.pushplusChannelControl = [[UISegmentedControl alloc] initWithItems:@[ @"公众号(默认)", @"微信ClawBot", @"新消息ClawBot" ]];
    self.pushplusChannelControl.selectedSegmentIndex = 0;
    [self.pushplusChannelControl addTarget:self action:@selector(configChanged) forControlEvents:UIControlEventValueChanged];
    [row addArrangedSubview:l];
    [row addArrangedSubview:self.pushplusChannelControl];
    return row;
}

- (UIView *)switchRowWithTitle:(NSString *)title subtitle:(NSString *)subtitle control:(UISwitch *)control {
    UIView *container = [[UIView alloc] init];
    UILabel *t = [self makeLabel:title font:[UIFont systemFontOfSize:15] color:[UIColor labelColor]];
    UILabel *s = [self makeLabel:subtitle font:[UIFont systemFontOfSize:12] color:[UIColor secondaryLabelColor]];
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[ t, s ]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    control.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:labels];
    [container addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [labels.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [labels.topAnchor constraintEqualToAnchor:container.topAnchor],
        [labels.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        [labels.trailingAnchor constraintLessThanOrEqualToAnchor:control.leadingAnchor constant:-8],
        [control.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
        [control.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
    ]];
    return container;
}

- (void)buildUI {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:self.scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-16],
    ]];

    // Header
    UILabel *title = [self makeLabel:@"短信自动转发" font:[UIFont boldSystemFontOfSize:28] color:[UIColor labelColor]];
    [stack addArrangedSubview:title];
    UILabel *sub = [self makeLabel:@"TrollStore 版 · 本机只读 sms.db · 多通道同时推送 · 每渠道关键词路由"
                              font:[UIFont systemFontOfSize:13] color:[UIColor secondaryLabelColor]];
    [stack addArrangedSubview:sub];

    // Status card
    self.statusLabel = [self makeLabel:@"" font:[UIFont systemFontOfSize:13] color:[UIColor secondaryLabelColor]];
    [stack addArrangedSubview:[self cardWithContentView:self.statusLabel]];

    // Usage hint
    UILabel *hint = [self makeLabel:@"用法：可同时开启多个渠道，一条短信会并发（依次）推送到所有命中渠道。每个渠道的「关键词路由」留空表示全部转发；多个关键词用逗号、分号或换行分隔，命中任一即转发（匹配发件人与正文）。「只转发验证码短信」「只转发 SMS」为全局开关。"
                               font:[UIFont systemFontOfSize:12] color:[UIColor secondaryLabelColor]];
    [stack addArrangedSubview:[self cardWithContentView:hint]];

    // Channels
    [stack addArrangedSubview:[self channelCardTitle:@"Bark"
        desc:@"POST JSON 到 Bark 地址（官方或自建）"
        enableKey:kKeyEnBark keywordKey:kKeyKwBark
        fieldSpecs:@[
            @[ kKeyBarkUrl, @"https://api.day.app/你的BarkKey", @NO, @(UIKeyboardTypeURL) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"PushPlus"
        desc:@"填 token，或完整的 send 地址"
        enableKey:kKeyEnPushPlus keywordKey:kKeyKwPushPlus
        fieldSpecs:@[
            @[ kKeyPushPlusToken, @"PushPlus token，或 https://www.pushplus.plus/send?token=…", @NO, @(UIKeyboardTypeURL) ],
        ] extraViews:@[ [self pushplusChannelRow] ]]];

    [stack addArrangedSubview:[self channelCardTitle:@"飞书"
        desc:@"群机器人 Webhook；开启签名校验时填加签密钥"
        enableKey:kKeyEnFeishu keywordKey:kKeyKwFeishu
        fieldSpecs:@[
            @[ kKeyFeishuWebhook, @"https://open.feishu.cn/open-apis/bot/v2/hook/…", @NO, @(UIKeyboardTypeURL) ],
            @[ kKeyFeishuSecret, @"加签密钥（可选）", @YES, @(UIKeyboardTypeDefault) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"企业微信"
        desc:@"群机器人 Webhook 地址（消息文本上限约 2048 字节，超长自动截断）"
        enableKey:kKeyEnWeCom keywordKey:kKeyKwWeCom
        fieldSpecs:@[
            @[ kKeyWecomWebhook, @"https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…", @NO, @(UIKeyboardTypeURL) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"钉钉"
        desc:@"群机器人 Webhook；开启加签时填加签密钥"
        enableKey:kKeyEnDingTalk keywordKey:kKeyKwDingTalk
        fieldSpecs:@[
            @[ kKeyDingtalkWebhook, @"https://oapi.dingtalk.com/robot/send?access_token=…", @NO, @(UIKeyboardTypeURL) ],
            @[ kKeyDingtalkSecret, @"加签密钥（可选）", @YES, @(UIKeyboardTypeDefault) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"Telegram"
        desc:@"Bot Token（BotFather）+ Chat ID（个人/群/频道）"
        enableKey:kKeyEnTelegram keywordKey:kKeyKwTelegram
        fieldSpecs:@[
            @[ kKeyTgToken, @"Bot Token：123456:ABC…", @YES, @(UIKeyboardTypeDefault) ],
            @[ kKeyTgChatId, @"Chat ID（群组为负数，如 -1001234567890）", @NO, @(UIKeyboardTypeDefault) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"邮箱"
        desc:@"QQ：smtp.qq.com/465（密码填授权码）；163：smtp.163.com/465；Gmail：smtp.gmail.com/465（应用专用密码）"
        enableKey:kKeyEnEmail keywordKey:kKeyKwEmail
        fieldSpecs:@[
            @[ kKeySmtpHost, @"SMTP 服务器，如 smtp.qq.com", @NO, @(UIKeyboardTypeURL) ],
            @[ kKeySmtpPort, @"端口（默认 465，SSL）", @NO, @(UIKeyboardTypeNumberPad) ],
            @[ kKeySmtpUser, @"发件邮箱，如 123456@qq.com", @NO, @(UIKeyboardTypeEmailAddress) ],
            @[ kKeySmtpPass, @"邮箱授权码 / 应用专用密码", @YES, @(UIKeyboardTypeDefault) ],
            @[ kKeyMailTo, @"收件邮箱（多个用逗号分隔）", @NO, @(UIKeyboardTypeEmailAddress) ],
        ] extraViews:nil]];

    [stack addArrangedSubview:[self channelCardTitle:@"通用 Webhook"
        desc:@"POST JSON，字段：title / body / text / from / service / time"
        enableKey:kKeyEnWebhook keywordKey:kKeyKwWebhook
        fieldSpecs:@[
            @[ kKeyWebhookUrl, @"https://your.server/webhook", @NO, @(UIKeyboardTypeURL) ],
        ] extraViews:nil]];

    // Global switches
    self.otpSwitch = [[UISwitch alloc] init];
    [self.otpSwitch addTarget:self action:@selector(configChanged) forControlEvents:UIControlEventValueChanged];
    UIView *otpRow = [self switchRowWithTitle:@"只转发验证码短信" subtitle:@"正文含 验证码/OTP/code 等关键词才转发（全局）" control:self.otpSwitch];
    [stack addArrangedSubview:[self cardWithContentView:otpRow]];

    self.smsOnlySwitch = [[UISwitch alloc] init];
    [self.smsOnlySwitch addTarget:self action:@selector(configChanged) forControlEvents:UIControlEventValueChanged];
    UIView *smsRow = [self switchRowWithTitle:@"只转发 SMS（忽略 iMessage）" subtitle:@"关闭后 iMessage 也会一起转发（全局）" control:self.smsOnlySwitch];
    [stack addArrangedSubview:[self cardWithContentView:smsRow]];

    // Buttons
    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.startButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    self.startButton.layer.cornerRadius = 12;
    [self.startButton setTitle:@"开始监听" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.backgroundColor = [UIColor systemBlueColor];
    [self.startButton addTarget:self action:@selector(toggleRunning) forControlEvents:UIControlEventTouchUpInside];
    [self.startButton.heightAnchor constraintEqualToConstant:50].active = YES;
    [stack addArrangedSubview:self.startButton];

    self.testButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.testButton.titleLabel.font = [UIFont systemFontOfSize:16];
    [self.testButton setTitle:@"发送测试推送（所有已启用渠道）" forState:UIControlStateNormal];
    [self.testButton addTarget:self action:@selector(sendTest) forControlEvents:UIControlEventTouchUpInside];
    [self.testButton.heightAnchor constraintEqualToConstant:40].active = YES;
    [stack addArrangedSubview:self.testButton];

    // Log
    UILabel *logTitle = [self makeLabel:@"运行日志" font:[UIFont boldSystemFontOfSize:15] color:[UIColor labelColor]];
    [stack addArrangedSubview:logTitle];
    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.textColor = [UIColor labelColor];
    self.logView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.logView.layer.cornerRadius = 12;
    self.logView.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.logView.heightAnchor constraintEqualToConstant:220].active = YES;
    [stack addArrangedSubview:self.logView];
}

#pragma mark Config <-> UI

- (void)loadConfigIntoUI {
    ForwardEngine *e = [ForwardEngine shared];
    for (NSUInteger i = 0; i < self.configFields.count; i++) {
        self.configFields[i].text = [e configStringForKey:self.configFieldKeys[i]];
    }
    for (NSUInteger i = 0; i < self.configSwitches.count; i++) {
        self.configSwitches[i].on = [e configBoolForKey:self.configSwitchKeys[i]];
    }
    NSString *pp = [e configStringForKey:kKeyPushPlusChannel];
    NSInteger ppIdx = 0;
    if ([pp isEqualToString:@"clawbot"]) ppIdx = 1;
    else if ([pp isEqualToString:@"cmcc"]) ppIdx = 2;
    self.pushplusChannelControl.selectedSegmentIndex = ppIdx;
    self.otpSwitch.on = [e configBoolForKey:kKeyOnlyOTP];
    self.smsOnlySwitch.on = [e configBoolForKey:kKeyOnlySMS];
}

- (void)configChanged {
    ForwardEngine *e = [ForwardEngine shared];
    BOOL changed = NO;

    for (NSUInteger i = 0; i < self.configFields.count; i++) {
        UITextField *f = self.configFields[i];
        NSString *key = self.configFieldKeys[i];
        NSString *val = f.secureTextEntry ? (f.text ?: @"") : Trim(f.text);
        if (![val isEqualToString:[e configStringForKey:key]]) {
            [e setConfigString:val forKey:key];
            changed = YES;
        }
    }
    for (NSUInteger i = 0; i < self.configSwitches.count; i++) {
        BOOL on = self.configSwitches[i].isOn;
        NSString *key = self.configSwitchKeys[i];
        if (on != [e configBoolForKey:key]) {
            [e setConfigBool:on forKey:key];
            changed = YES;
        }
    }
    if (self.otpSwitch.isOn != [e configBoolForKey:kKeyOnlyOTP]) {
        [e setConfigBool:self.otpSwitch.isOn forKey:kKeyOnlyOTP];
        changed = YES;
    }
    if (self.smsOnlySwitch.isOn != [e configBoolForKey:kKeyOnlySMS]) {
        [e setConfigBool:self.smsOnlySwitch.isOn forKey:kKeyOnlySMS];
        changed = YES;
    }
    NSArray<NSString *> *ppValues = @[ @"", @"clawbot", @"cmcc" ];
    NSInteger ppIdx = self.pushplusChannelControl.selectedSegmentIndex;
    NSString *ppVal = (ppIdx >= 0 && ppIdx < (NSInteger)ppValues.count) ? ppValues[(NSUInteger)ppIdx] : @"";
    if (![ppVal isEqualToString:[e configStringForKey:kKeyPushPlusChannel]]) {
        [e setConfigString:ppVal forKey:kKeyPushPlusChannel];
        changed = YES;
    }
    if (!changed) return;
    [e saveConfig];
    if ([e isHelperRunning]) [e restartHelper];
}

- (void)refreshUI {
    ForwardEngine *e = [ForwardEngine shared];
    NSString *st = [e statusText] ?: @"";
    if (![self.statusLabel.text isEqualToString:st]) self.statusLabel.text = st;

    BOOL helper = [e isHelperRunning];
    BOOL running = helper || e.running;
    self.statusLabel.textColor = (!running && e.savedRunning) ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];

    NSString *log = [e logText] ?: @"";
    if (![self.logView.text isEqualToString:log]) {
        self.logView.text = log;
        if (log.length > 0) [self.logView scrollRangeToVisible:NSMakeRange(log.length - 1, 1)];
    }

    NSString *title = running ? @"停止监听" : @"开始监听";
    if (![[self.startButton titleForState:UIControlStateNormal] isEqualToString:title]) {
        [self.startButton setTitle:title forState:UIControlStateNormal];
        self.startButton.backgroundColor = running ? [UIColor systemRedColor] : [UIColor systemBlueColor];
    }
    self.startButton.enabled = YES;
}

#pragma mark Actions

- (void)toggleRunning {
    [self dismissKeyboard];
    ForwardEngine *e = [ForwardEngine shared];
    if ([e isHelperRunning] || e.running) {
        [e stopHelper];
        [self refreshUI];
        return;
    }
    [self configChanged];
    NSString *checkErr = [e channelsConfigError];
    if (checkErr) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"无法开始监听"
                                                                    message:checkErr preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
    NSString *err = nil;
    if (![e startHelperWithError:&err]) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"后台守护未能启动"
                                                                    message:[NSString stringWithFormat:@"%@\n\n已降级为前台监听：App 留在前台时仍可转发，切到后台或锁屏后会暂停。", err ?: @"未知原因"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    }
    [self refreshUI];
}

- (void)sendTest {
    [self dismissKeyboard];
    [self configChanged];
    ForwardEngine *e = [ForwardEngine shared];
    NSString *checkErr = [e channelsConfigError];
    if (checkErr) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"配置不完整" message:checkErr preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
    self.testButton.enabled = NO;
    [self.testButton setTitle:@"发送中…" forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    [e sendTestWithCompletion:^(BOOL ok, NSString *msg) {
        weakSelf.testButton.enabled = YES;
        [weakSelf.testButton setTitle:@"发送测试推送（所有已启用渠道）" forState:UIControlStateNormal];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:(ok ? @"测试已发送" : @"测试存在失败")
                                                                    message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [weakSelf presentViewController:ac animated:YES completion:nil];
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self configChanged];
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    [self configChanged];
}

@end

#pragma mark - AppDelegate

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *root = [[ViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    ForwardEngine *e = [ForwardEngine shared];
    if (e.savedRunning && !e.running && ![e isHelperRunning]) {
        [e startHelperWithError:NULL];
    }
}

@end
