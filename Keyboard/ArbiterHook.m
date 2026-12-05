#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface YahArbiterHostCache : NSObject
+ (void)activateArbiterCheck;
+ (nullable NSString *)bundleIDForPID:(NSNumber *)pid;
+ (NSString *)debugSummary;
@end

static NSMutableDictionary<NSNumber *, NSString *> *sPidToBundle = nil;
static NSString *sHookStatus = @"not_loaded";
static NSString *sEnabledHookStatus = @"not_installed";
static NSInteger sCallCount = 0;
static NSString *sLastSeen = @"none";
static void (*sOrigSetCurrentClientState)(id, SEL, id) = NULL;

static BOOL YahArbiterEnabledAlwaysYes(id self, SEL _cmd) {
    return YES;
}

static void YahSetCurrentClientState(id self, SEL _cmd, id state) {
    if (sOrigSetCurrentClientState) {
        sOrigSetCurrentClientState(self, _cmd, state);
    }
    if (state) {
        @synchronized([YahArbiterHostCache class]) {
            sCallCount += 1;
        }
        int32_t pid = 0;
        NSString *bundleID = nil;
        @try {
            SEL pidSel = NSSelectorFromString(@"processIdentifier");
            if ([state respondsToSelector:pidSel]) {
                id v = [state valueForKey:@"processIdentifier"];
                if ([v isKindOfClass:[NSNumber class]]) pid = [(NSNumber *)v intValue];
            } else {
                Ivar iv = class_getInstanceVariable([state class], "_processIdentifier");
                if (iv) {
                    id v = [state valueForKey:@"_processIdentifier"];
                    if ([v isKindOfClass:[NSNumber class]]) pid = [(NSNumber *)v intValue];
                }
            }
            SEL bundleSel = NSSelectorFromString(@"sourceBundleIdentifier");
            if ([state respondsToSelector:bundleSel]) {
                id v = [state valueForKey:@"sourceBundleIdentifier"];
                if ([v isKindOfClass:[NSString class]]) bundleID = (NSString *)v;
            } else {
                Ivar iv = class_getInstanceVariable([state class], "_sourceBundleIdentifier");
                if (iv) {
                    id v = object_getIvar(state, iv);
                    if ([v isKindOfClass:[NSString class]]) bundleID = (NSString *)v;
                }
            }
        } @catch (NSException *ignored) {}

        @synchronized([YahArbiterHostCache class]) {
            sLastSeen = [NSString stringWithFormat:@"%@(pid=%d,bundle=%@)",
                         NSStringFromClass([state class]), pid, bundleID ?: @"nil"];
            if (pid > 0 && bundleID.length > 0 && ![bundleID isEqualToString:@"<null>"]) {
                sPidToBundle[@(pid)] = bundleID;
            }
        }
    }
}

@implementation YahArbiterHostCache

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPidToBundle = [NSMutableDictionary new];

        // 1. Force +[_UIKeyboardArbiterClient enabled] to return YES.
        NSString *clientClsName = [@[@"_UIKeyboard", @"ArbiterClient"] componentsJoinedByString:@""];
        Class clientCls = NSClassFromString(clientClsName);
        if (clientCls) {
            SEL enabledSel = NSSelectorFromString(@"enabled");
            Method enabledMethod = class_getClassMethod(clientCls, enabledSel);
            if (enabledMethod) {
                method_setImplementation(enabledMethod, (IMP)YahArbiterEnabledAlwaysYes);
                sEnabledHookStatus = @"ok";
            } else {
                sEnabledHookStatus = @"method_missing";
            }
        } else {
            sEnabledHookStatus = @"class_missing";
        }

        // 2. Hook -[_UIKeyboardArbiterClientInputDestination setCurrentClientState:].
        NSString *destClsName = [@[@"_UIKeyboard", @"ArbiterClient", @"InputDestination"] componentsJoinedByString:@""];
        Class destCls = NSClassFromString(destClsName);
        if (!destCls) {
            sHookStatus = @"class_missing";
            return;
        }
        NSString *selName = [@[@"setCurrent", @"ClientState:"] componentsJoinedByString:@""];
        SEL sel = NSSelectorFromString(selName);
        Method method = class_getInstanceMethod(destCls, sel);
        if (!method) {
            sHookStatus = @"method_missing";
            return;
        }
        sOrigSetCurrentClientState = (void (*)(id, SEL, id))method_getImplementation(method);
        method_setImplementation(method, (IMP)YahSetCurrentClientState);
        sHookStatus = @"installed_in_load";
    });
}

+ (void)activateArbiterCheck {
    NSString *clientClsName = [@[@"_UIKeyboard", @"ArbiterClient"] componentsJoinedByString:@""];
    Class clientCls = NSClassFromString(clientClsName);
    if (!clientCls) return;
    SEL sharedSel = NSSelectorFromString([@[@"automaticShared", @"ArbiterClient"] componentsJoinedByString:@""]);
    if (![clientCls respondsToSelector:sharedSel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id client = [clientCls performSelector:sharedSel];
    SEL checkSel = NSSelectorFromString([@[@"check", @"Connection"] componentsJoinedByString:@""]);
    if (client && [client respondsToSelector:checkSel]) {
        [client performSelector:checkSel];
    }
#pragma clang diagnostic pop
}

+ (nullable NSString *)bundleIDForPID:(NSNumber *)pid {
    @synchronized(self) {
        return sPidToBundle[pid];
    }
}

+ (NSString *)debugSummary {
    @synchronized(self) {
        return [NSString stringWithFormat:@"en=%@ status=%@ calls=%ld last=%@ cached=%lu",
                sEnabledHookStatus, sHookStatus, (long)sCallCount, sLastSeen, (unsigned long)sPidToBundle.count];
    }
}

@end
