#import "BarSpaceBridge.h"
#import <dlfcn.h>
#import <objc/runtime.h>

// This service is system-private. Missing selectors, incompatible signatures and
// unexpected payloads are all ordinary "unavailable" cases on a future macOS.
@protocol BSSystemChargeService <NSObject>
- (instancetype)initWithClientName:(NSString *)name;
- (BOOL)isMCLSupported;
- (NSArray<NSNumber *> *)availableChargeLimitsWithError:(NSError **)error;
- (uint8_t)getMCLLimitWithError:(NSError **)error;
- (uint64_t)isMCLCurrentlyEnabled:(NSError **)error;
- (BOOL)setMCLLimit:(uint8_t)value error:(NSError **)error;
- (BOOL)disableMCL:(NSError **)error;
@end

// Check the ABI without hard-coding offsets or looking up unrelated methods.
static BOOL methodMatches(Class cls, SEL selector, const char *result, const char *arg1, const char *arg2) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return NO;
    NSMethodSignature *type = [NSMethodSignature signatureWithObjCTypes:encoding];
    NSUInteger count = arg2 ? 4 : (arg1 ? 3 : 2);
    return type && type.numberOfArguments == count && !strcmp(type.methodReturnType, result) &&
        (!arg1 || !strcmp([type getArgumentTypeAtIndex:2], arg1)) &&
        (!arg2 || !strcmp([type getArgumentTypeAtIndex:3], arg2));
}

static BOOL supportsWrites(id<BSSystemChargeService> service) {
    Class cls = [service class];
    return methodMatches(cls, @selector(setMCLLimit:error:), @encode(BOOL), @encode(uint8_t), "^@") &&
        methodMatches(cls, @selector(disableMCL:), @encode(BOOL), "^@", NULL);
}

static id<BSSystemChargeService> _Nullable chargeClient(void) {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_NOW | RTLD_LOCAL);
    });
    if (!framework) return nil;
    Class cls = NSClassFromString(@"PowerUISmartChargeClient");
    if (!cls || !methodMatches(cls, @selector(initWithClientName:), "@", "@", NULL) ||
        !methodMatches(cls, @selector(isMCLSupported), @encode(BOOL), NULL, NULL) ||
        !methodMatches(cls, @selector(availableChargeLimitsWithError:), "@", "^@", NULL) ||
        !methodMatches(cls, @selector(getMCLLimitWithError:), @encode(uint8_t), "^@", NULL) ||
        !methodMatches(cls, @selector(isMCLCurrentlyEnabled:), @encode(uint64_t), "^@", NULL)) return nil;
    id<BSSystemChargeService> client = [(id<BSSystemChargeService>)[cls alloc]
        initWithClientName:@"BarSpace"];
    if (!client || [client class] != cls) return nil;
    return [client isMCLSupported] ? client : nil;
}

static NSArray<NSNumber *> *validatedChoices(id<BSSystemChargeService> client) {
    NSError *error = nil;
    NSArray *choices = [client availableChargeLimitsWithError:&error];
    if (error || ![choices isKindOfClass:NSArray.class]) return @[];
    NSMutableOrderedSet<NSNumber *> *result = [NSMutableOrderedSet orderedSet];
    for (id entry in choices) {
        if (![entry isKindOfClass:NSNumber.class]) continue;
        NSInteger value = [entry integerValue];
        if (value >= 80 && value <= 100 && value == [entry doubleValue]) [result addObject:@(value)];
    }
    return [result.array sortedArrayUsingSelector:@selector(compare:)];
}

NSDictionary<NSString *, id> *BSReadNativeLimit(void) {
    @try {
        id<BSSystemChargeService> client = chargeClient();
        if (!client) return @{@"error": @"serviceUnavailable"};
        NSError *error = nil;
        NSInteger value = [client getMCLLimitWithError:&error];
        if (error) return @{@"error": @"readFailed"};
        BOOL enabled = [client isMCLCurrentlyEnabled:&error] != 0;
        if (error) return @{@"error": @"statusFailed"};
        if (!enabled) value = 100;
        if (value < 1 || value > 100) return @{@"error": @"invalidLimit"};
        NSArray *choices = validatedChoices(client);
        if (!supportsWrites(client) ||
            ![choices containsObject:@(value)] || choices.count < 2) {
            return @{@"limit": @(value), @"error": @"settingsOnly"};
        }
        return @{@"limit": @(value), @"choices": choices};
    } @catch (NSException *exception) {
        return @{@"error": @"accessFailed"};
    }
}

NSString *BSSetNativeLimit(NSInteger value) {
    @try {
        id<BSSystemChargeService> client = chargeClient();
        if (!client || !supportsWrites(client) || value < 80 || value > 100 || ![validatedChoices(client) containsObject:@(value)]) {
            return @"choiceUnavailable";
        }
        NSError *error = nil;
        BOOL ok = value == 100 ? [client disableMCL:&error] : [client setMCLLimit:(uint8_t)value error:&error];
        if (!ok || error) return @"rejected";
        return nil;
    } @catch (NSException *exception) {
        return @"interrupted";
    }
}
