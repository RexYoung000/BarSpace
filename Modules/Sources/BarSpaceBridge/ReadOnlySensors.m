#import "BarSpaceBridge.h"
#import <IOKit/IOKitLib.h>
#import <sys/sysctl.h>
#import <math.h>

// Read-only AppleSMC transport. Only a fixed, local sensor list can reach it.
typedef struct { uint32_t size, kind; uint8_t attributes; } SensorInfo;
typedef struct {
    uint32_t key;
    uint8_t version[6];
    uint16_t headerVersion, headerLength;
    uint32_t reserved[3];
    SensorInfo info;
    uint8_t result, status, operation;
    uint32_t padding;
    uint8_t payload[32];
} SensorMessage;
_Static_assert(sizeof(SensorMessage) == 80, "Unexpected sensor record layout");

static uint32_t sensorCode(const char *s) {
    return ((uint32_t)s[0] << 24) | ((uint32_t)s[1] << 16) | ((uint32_t)s[2] << 8) | (uint32_t)s[3];
}

@implementation BSReadOnlySensors {
    io_connect_t _connection;
    NSMutableDictionary<NSNumber *, NSData *> *_info;
    NSString *_cpuKeys;
    NSInteger _cpuSensorCount;
    double _cpuPeakTemperature;
}
- (instancetype)init {
    if ((self = [super init])) {
        _info = [NSMutableDictionary dictionary];
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (service) {
            if (IOServiceOpen(service, mach_task_self(), 0, &_connection) != KERN_SUCCESS) _connection = 0;
            IOObjectRelease(service);
        }
        char cpu[192] = {};
        size_t length = sizeof cpu;
        if (sysctlbyname("machdep.cpu.brand_string", cpu, &length, NULL, 0) == 0) {
            // The name alone doesn't establish that a sensor exists. Read only validated keys.
            if (strstr(cpu, "Apple M5")) _cpuKeys = @"048CGKORUXadgjmpuy";
        }
    }
    return self;
}
- (void)dealloc {
    if (_connection) IOServiceClose(_connection);
}
- (NSInteger)cpuSensorCount { return _cpuSensorCount; }

- (BOOL)read:(SensorMessage)query into:(SensorMessage *)result {
    if (!_connection || (query.operation != 9 && query.operation != 5)) return NO;
    size_t size = sizeof(SensorMessage);
    memset(result, 0, size);
    return IOConnectCallStructMethod(_connection, 2, &query, sizeof query, result, &size) == KERN_SUCCESS &&
        size == sizeof(SensorMessage) && !result->result && !result->status;
}

- (double)reading:(const char *)name {
    if (!_connection) return NAN;
    SensorMessage request = {.key = sensorCode(name), .operation = 9};
    SensorMessage answer = {};
    NSNumber *code = @(request.key);
    NSData *cached = _info[code];
    if (cached) {
        if (cached.length != sizeof(SensorInfo)) return NAN;
        [cached getBytes:&request.info length:sizeof(SensorInfo)];
    } else {
        if (![self read:request into:&answer] || answer.info.size == 0 || answer.info.size > 32) {
            _info[code] = [NSData data];
            return NAN;
        }
        request.info = answer.info;
        _info[code] = [NSData dataWithBytes:&request.info length:sizeof request.info];
    }
    request.operation = 5;
    if (![self read:request into:&answer]) return NAN;
#if defined(__arm64__)
    // The signed battery gauge on Apple silicon reports little-endian mW, mA
    // and mV. Only interpret the three exact key/type pairs we sampled.
    if (request.key == sensorCode("B0AP")) {
        if (request.info.kind != sensorCode("si32") || request.info.size != 4) return NAN;
        int32_t mw;
        memcpy(&mw, answer.payload, sizeof mw);
        return mw / 1000.0;
    }
    if (request.key == sensorCode("B0AC")) {
        if (request.info.kind != sensorCode("si16") || request.info.size != 2) return NAN;
        int16_t ma;
        memcpy(&ma, answer.payload, sizeof ma);
        return ma / 1000.0;
    }
    if (request.key == sensorCode("B0AV")) {
        if (request.info.kind != sensorCode("ui16") || request.info.size != 2) return NAN;
        uint16_t mv;
        memcpy(&mv, answer.payload, sizeof mv);
        return mv / 1000.0;
    }
#endif
    if (request.info.kind == sensorCode("flt ") && request.info.size == sizeof(float)) {
        float value;
        memcpy(&value, answer.payload, sizeof value);
        return isfinite(value) ? value : NAN;
    }
    // Only the floating-point TW0P format has been verified.
    if (request.key == sensorCode("TW0P")) return NAN;
    if (request.info.kind == sensorCode("sp78") && request.info.size == 2) {
        return (int16_t)(answer.payload[0] * 256 + answer.payload[1]) / 256.0;
    }
    return NAN;
}

- (double)processorTemperature {
    double sum = 0;
    _cpuSensorCount = 0;
    _cpuPeakTemperature = NAN;
    char name[] = "Tp00";
    for (NSUInteger i = 0; i < _cpuKeys.length; i++) {
        name[3] = (char)[_cpuKeys characterAtIndex:i];
        double value = [self reading:name];
        if (value > 2 && value < 130) {
            sum += value;
            if (!_cpuSensorCount || value > _cpuPeakTemperature) _cpuPeakTemperature = value;
            _cpuSensorCount++;
        }
    }
    return _cpuSensorCount ? sum / _cpuSensorCount : NAN;
}
- (double)cpuPeakTemperature { return _cpuSensorCount ? _cpuPeakTemperature : NAN; }
- (double)airportTemperature {
    double value = [self reading:"TW0P"];
    return value > 2 && value < 130 ? value : NAN;
}
- (double)batteryTemperature {
    double a = [self reading:"TB1T"], b = [self reading:"TB2T"];
    BOOL goodA = a > 0 && a < 100, goodB = b > 0 && b < 100;
    if (goodA && goodB) return (a + b) * 0.5;
    return goodA ? a : goodB ? b : NAN;
}
- (double)batteryPower { return [self reading:"PPBR"]; }
- (double)signedBatteryWatts {
#if defined(__arm64__)
    return [self reading:"B0AP"];
#else
    return NAN;
#endif
}
- (double)batteryCurrentWatts {
#if defined(__arm64__)
    double amps = [self reading:"B0AC"], volts = [self reading:"B0AV"];
    return volts >= 1 && volts <= 60 && fabs(amps) < 30 ? amps * volts : NAN;
#else
    return NAN;
#endif
}
- (double)systemLoad { return [self reading:"PSTR"]; }
- (double)adapterInput { return [self reading:"PDTR"]; }
@end
