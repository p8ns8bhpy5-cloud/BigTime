//
//  XYBTClockController.m
//

#import "XYBTClockController.h"
#import "XYBTConfig.h"
#import "XYBTFontEngine.h"
#import "XYBTLog.h"
#import <objc/runtime.h>
#import <CoreText/CoreText.h>

#pragma mark - 标签关联状态

@interface XYBTLabelState : NSObject
@property (nonatomic, weak) UILabel *label;
@property (nonatomic, weak) UIView *host;
@property (nonatomic, strong) UIFont *originalFont;
@property (nonatomic, copy) NSString *lastText;
@property (nonatomic, assign) BOOL attached;
@property (nonatomic, assign) BOOL applying; // 正在程序化设置字体，防止 setFont hook 递归
@property (nonatomic, assign) CGRect lastAppliedBounds;
@end

@implementation XYBTLabelState
@end

static const void *kXYBTLabelStateKey = &kXYBTLabelStateKey;

#pragma mark - 控制器

@interface XYBTClockController ()
@property (nonatomic, strong) NSMutableSet<XYBTLabelState *> *states; // 弱引用 label，用 NSHashTable 更合适
@property (nonatomic, strong) NSHashTable<UILabel *> *labels;
@property (nonatomic, assign) double dynamicHeightAxis;
@property (nonatomic, assign) BOOL hasDynamicAxis;
@end

@implementation XYBTClockController

+ (instancetype)shared {
    static XYBTClockController *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[XYBTClockController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _labels = [NSHashTable weakObjectsHashTable];
        _dynamicHeightAxis = 100.0;
    }
    return self;
}

- (double)currentHeightAxis {
    if (self.hasDynamicAxis) return self.dynamicHeightAxis;
    return [XYBTConfig heightAxis];
}

- (BOOL)isAttached:(UILabel *)label {
    if (!label) return NO;
    XYBTLabelState *st = objc_getAssociatedObject(label, kXYBTLabelStateKey);
    return st.attached;
}

- (XYBTLabelState *)stateForLabel:(UILabel *)label create:(BOOL)create {
    XYBTLabelState *st = objc_getAssociatedObject(label, kXYBTLabelStateKey);
    if (!st && create) {
        st = [[XYBTLabelState alloc] init];
        st.label = label;
        st.originalFont = label.font;
        objc_setAssociatedObject(label, kXYBTLabelStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.labels addObject:label];
    }
    return st;
}

#pragma mark - 挂接

- (void)attachLabel:(UILabel *)label host:(UIView *)host {
    if (!label || ![label isKindOfClass:[UILabel class]]) return;
    if (![XYBTConfig enabled]) return;

    NSString *text = label.text ?: label.attributedText.string;

    // 识别策略（双轨）：
    //  A) 全局 hook（host==nil，来自 setText/setFont）：只认“完整时间” HH:MM，避免误伤。
    //  B) 纯时钟宿主子树遍历（host 是 CSProminentTimeView/CSProminentDisplayView 等）：
    //     除完整时间外，还认“纯数字时间分量”（iOS17 大时钟可能把小时/分钟拆成两个
    //     独立 label，冒号单独成视图）。日期宿主 SBFLockScreenDateView 不放宽，避免误挂日号。
    BOOL isTime = [self looksLikeTimeText:text];
    if (!isTime && host && [self isPureClockHost:host]) {
        isTime = [self looksLikeClockComponentText:text];
    }
    if (!isTime) {
        // 诊断：时钟宿主子树内的非时间 label 也记录一次，便于真机确认大时钟真实结构。
        if (host) [self logHostLabelOnce:label text:text];
        return;
    }

    XYBTLabelState *st = [self stateForLabel:label create:YES];
    if (host) st.host = host;
    if (!st.attached) {
        st.attached = YES;
        st.originalFont = label.font ?: st.originalFont;
        XYBTLogAlways(@"[Clock] attach time label class=%@ text=%@ font=%@ host=%@",
                      NSStringFromClass(label.class), text, label.font,
                      NSStringFromClass(host.class));
    }
    [self applyToLabel:label state:st];
}

// 纯时钟宿主（不含日期/星期）：这些子树内的纯数字 label 才可能是小时/分钟分量。
- (BOOL)isPureClockHost:(UIView *)host {
    NSString *cn = NSStringFromClass(host.class) ?: @"";
    static NSArray<NSString *> *pure = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pure = @[@"CSProminentTimeView", @"CSProminentDisplayView", @"_UIAnimatingLabel"];
    });
    for (NSString *p in pure) {
        if ([cn isEqualToString:p] || [cn containsString:p]) return YES;
    }
    return NO;
}

// 时钟宿主子树内的诊断：每个 label 只记录一次（用关联对象标记），避免 layout 高频刷屏。
- (void)logHostLabelOnce:(UILabel *)label text:(NSString *)text {
    static const void *kLoggedKey = &kLoggedKey;
    if (objc_getAssociatedObject(label, kLoggedKey)) return;
    objc_setAssociatedObject(label, kLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    XYBTLog(@"[Clock] host label class=%@ text=%@ font=%@",
            NSStringFromClass(label.class), text ?: @"<nil>", label.font);
}

// 纯数字时间分量：1~2 位数字（小时/分钟），或带 AM/PM 的短文本。仅在时钟宿主子树内使用。
- (BOOL)looksLikeClockComponentText:(NSString *)text {
    if (text.length == 0 || text.length > 6) return NO;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || trimmed.length > 4) return NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    // 纯 1~2 位数字（小时 0-23 / 分钟 00-59）。
    if (trimmed.length <= 2 &&
        [[trimmed stringByTrimmingCharactersInSet:digits] length] == 0) {
        NSInteger v = trimmed.integerValue;
        if (v >= 0 && v <= 59) return YES;
    }
    return NO;
}

- (BOOL)looksLikeTimeText:(NSString *)text {
    if (text.length == 0 || text.length > 24) return NO;
    // 必须含冒号，且冒号两侧主要是数字（HH:MM）。
    NSRange colon = [text rangeOfString:@":"];
    if (colon.location == NSNotFound) return NO;
    NSString *head = [text substringToIndex:colon.location];
    NSString *tail = [text substringFromIndex:colon.location + 1];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    BOOL headOk = head.length > 0 &&
        [[head stringByTrimmingCharactersInSet:digits] length] <= 2; // 允许“上午 ”等前缀
    BOOL tailOk = tail.length > 0 &&
        [[tail stringByTrimmingCharactersInSet:digits] length] <= 4; // 允许 “30 PM”
    return headOk && tailOk;
}

#pragma mark - 应用字体

- (void)applyToLabel:(UILabel *)label state:(XYBTLabelState *)st {
    if (!label || !st.attached) return;
    if (![XYBTConfig enabled]) return;
    // 重入保护：本方法内部会 label.font=...，这会再次触发全局 setFont: hook，
    // 若不拦截会无限递归栈溢出。正在应用时直接返回。
    if (st.applying) return;

    NSString *text = label.text ?: label.attributedText.string;
    if (text.length == 0) return;

    st.applying = YES;
    @try {
        [self applyToLabelInner:label state:st text:text];
    } @finally {
        st.applying = NO;
    }
}

- (void)applyToLabelInner:(UILabel *)label state:(XYBTLabelState *)st text:(NSString *)text {
    // 1) 计算目标 pointSize：以系统原字体字号为基准 × SizeScale（若用户没调，默认 1.0）。
    CGFloat baseSize = st.originalFont.pointSize > 0 ? st.originalFont.pointSize : label.font.pointSize;
    if (baseSize <= 0) baseSize = 60.0;
    CGFloat size = baseSize * [XYBTConfig sizeScale];

    // 2) 构造变体字体（高度轴用当前动态值，回缩动画会逐帧改变它）。
    XYBTFontRequest *req = [[XYBTFontRequest alloc] init];
    req.pointSize = size;
    req.heightAxis = [self currentHeightAxis];
    req.widthAxis = [XYBTConfig widthAxis];
    req.weightAxis = [XYBTConfig weightAxis];
    req.fontFileName = [XYBTConfig fontFileName];

    CTFontRef ctFont = [[XYBTFontEngine shared] fontForRequest:req];
    if (!ctFont) {
        XYBTLog(@"[Clock] fontForRequest failed, keep original");
        return;
    }

    // 3) 用 CTFontDescriptor 构造 UIFont（UIFont 无公开 fontWithCTFont:）。
    CTFontDescriptorRef desc = CTFontCopyFontDescriptor(ctFont);
    UIFont *uiFont = nil;
    if (desc) {
        uiFont = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:size];
        CFRelease(desc);
    }
    if (!uiFont) {
        // 回退：用字体的 PostScript 名 + 字号。
        NSString *psName = (__bridge NSString *)CTFontCopyPostScriptName(ctFont);
        if (psName) uiFont = [UIFont fontWithName:psName size:size];
    }
    if (!uiFont) return;

    // 4) 替换字体（保留系统的颜色/对齐/行数等属性；只改字体）。
    //    用 attributedText 路径可同时保留 kern/颜色，但系统时钟标签多为普通 text，
    //    直接 setFont: 最简单且不会破坏系统布局；若标签有 attributedText 则重建。
    if (label.attributedText.length > 0 && label.text.length == 0) {
        NSMutableAttributedString *mas = [label.attributedText mutableCopy];
        [mas addAttribute:NSFontAttributeName value:uiFont range:NSMakeRange(0, mas.length)];
        label.attributedText = mas;
    } else {
        label.font = uiFont;
    }

    // 5) 按字体度量撑开 frame，避免高轴字形被裁剪（不使用 transform）。
    [self adjustFrameForLabel:label font:ctFont text:text state:st];

    st.lastText = text;
    st.lastAppliedBounds = label.bounds;
}

- (BOOL)isApplyingLabel:(UILabel *)label {
    if (!label) return NO;
    XYBTLabelState *st = objc_getAssociatedObject(label, kXYBTLabelStateKey);
    return st.applying;
}

- (void)adjustFrameForLabel:(UILabel *)label font:(CTFontRef)font text:(NSString *)text state:(XYBTLabelState *)st {
    if (!label.superview) return;
    XYBTFontMetrics *m = [[XYBTFontEngine shared] metricsForText:text font:font];
    if (m.width <= 0) return;

    CGRect frame = label.frame;
    CGFloat neededH = m.ascent + m.descent + m.leading;
    if (m.glyphDescent > m.descent) neededH += (m.glyphDescent - m.descent);
    // 高轴拉长后字形更高，按度量把高度撑开，并保持顶部/中心对齐，避免 baseline 为负被裁。
    CGFloat oldH = frame.size.height;
    CGFloat newH = ceil(neededH) + 2.0;
    if (newH > oldH + 0.5) {
        // 以 label 中心为锚点向下/向上扩展，避免跳动。
        CGFloat centerY = CGRectGetMidY(frame);
        frame.size.height = newH;
        frame.origin.y = centerY - newH / 2.0;
        label.frame = frame;
    }
    // 宽度按 CTLine 实际宽度 + 少量加粗补偿，避免末位被裁。
    CGFloat neededW = ceil(m.width) + 4.0;
    if (neededW > frame.size.width + 0.5) {
        CGFloat centerX = CGRectGetMidX(frame);
        frame.size.width = neededW;
        // 对齐方式决定扩展方向：居中则双向，左对齐向右，右对齐向左。
        if (label.textAlignment == NSTextAlignmentCenter) {
            frame.origin.x = centerX - neededW / 2.0;
        } else if (label.textAlignment == NSTextAlignmentRight) {
            frame.origin.x = centerX - neededW;
        }
        label.frame = frame;
    }
}

- (void)refreshAllLabels {
    if (![XYBTConfig enabled]) return;
    NSArray *labels = self.labels.allObjects;
    for (UILabel *label in labels) {
        XYBTLabelState *st = objc_getAssociatedObject(label, kXYBTLabelStateKey);
        if (st.attached) {
            [self applyToLabel:label state:st];
        }
    }
}

- (void)setDynamicHeightAxis:(double)axis {
    self.hasDynamicAxis = YES;
    self.dynamicHeightAxis = axis;
    // 动画每帧调用：只刷新字体，不打日志（高频）。
    [self refreshAllLabels];
}

- (void)resetDynamicHeightAxis {
    self.hasDynamicAxis = NO;
    self.dynamicHeightAxis = [XYBTConfig heightAxis];
    [self refreshAllLabels];
}

@end
