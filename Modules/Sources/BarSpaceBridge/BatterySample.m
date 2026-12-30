#import "BarSpaceBridge.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

static NSNumber *number(id value) {
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

NSDictionary<NSString *, NSNumber *> *BSBatterySample(void) {
    // Keep a whitelist of fields. Battery dictionaries also contain identifying strings.
    NSMutableDictionary<NSString *, NSNumber *> *data = [NSMutableDictionary dictionary];
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (info) {
        NSArray *sources = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
        for (id source in sources) {
            NSDictionary *details = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
            if (![details[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType]) continue;
            NSNumber *level = number(details[@kIOPSCurrentCapacityKey]);
            NSNumber *max = number(details[@kIOPSMaxCapacityKey]);
            if (level && max.doubleValue > 0) data[@"level"] = @(level.doubleValue * 100.0 / max.doubleValue);
            data[@"charging"] = number(details[@kIOPSIsChargingKey]);
            id currentSource = details[@kIOPSPowerSourceStateKey];
            if ([currentSource isEqual:@kIOPSACPowerValue]) data[@"plug"] = @YES;
            if ([currentSource isEqual:@kIOPSBatteryPowerValue]) data[@"plug"] = @NO;
            data[@"full"] = number(details[@kIOPSIsChargedKey]);
            // IOPSKeys.h: a runtime value is valid only on battery, when not charging.
            if ([currentSource isEqual:@kIOPSBatteryPowerValue] && [data[@"charging"] isEqual:@NO]) {
                data[@"runtime"] = number(details[@kIOPSTimeToEmptyKey]);
            }
            if ([data[@"charging"] isEqual:@YES]) data[@"toFull"] = number(details[@kIOPSTimeToFullChargeKey]);
            break;
        }
        CFRelease(info);
    }
    io_registry_entry_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (service) {
        NSDictionary *keys = @{@"level": @"CurrentCapacity", @"cycles": @"CycleCount",
            @"temperature": @"Temperature", @"mv": @"Voltage", @"ma": @"InstantAmperage",
            // The physical connection and IOPS's current power source can differ.
            @"charging": @"IsCharging", @"external": @"ExternalConnected", @"full": @"FullyCharged"};
        for (NSString *key in keys) {
            // IOPS takes priority, including a real zero or false. Only ask
            // the registry for missing values and registry-only fields.
            if (data[key]) continue;
            NSNumber *value = number(CFBridgingRelease(IORegistryEntryCreateCFProperty(service,
                (__bridge CFStringRef)keys[key], kCFAllocatorDefault, 0)));
            if (value) data[key] = @([value longLongValue]);
        }
        NSDictionary *power = CFBridgingRelease(IORegistryEntryCreateCFProperty(service,
                CFSTR("PowerTelemetryData"), kCFAllocatorDefault, 0));
        if ([power isKindOfClass:NSDictionary.class]) {
            for (NSString *k in @[@"BatteryPower", @"SystemPowerIn", @"SystemLoad"]) {
                if (number(power[k])) data[k] = @([power[k] longLongValue]);
            }
        }
        IOObjectRelease(service);
    }
    return data.count ? data : nil;
}
