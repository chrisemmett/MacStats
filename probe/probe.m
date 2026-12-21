// macstats-probe: samples hardware stats on macOS (Apple Silicon or Intel)
// and prints one JSON object per line to stdout. No root needed.
//
//   macstats-probe            -> sample forever, once per second
//   macstats-probe -i 2       -> sample every 2 seconds
//   macstats-probe --once     -> one sample and exit
//   macstats-probe --keys     -> dump every readable SMC key (debugging)

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <sys/sysctl.h>
#import <sys/mount.h>
#import <net/if.h>
#import <net/route.h>
#import <net/if_types.h>

// ---------------------------------------------------------------- SMC ----

typedef struct { char major, minor, build, reserved; UInt16 release; } SMCVers;
typedef struct { UInt16 version, length; UInt32 cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { UInt32 dataSize, dataType; UInt8 dataAttributes; } SMCKeyInfo;
typedef struct {
    UInt32 key;
    SMCVers vers;
    SMCPLimit pLimitData;
    SMCKeyInfo keyInfo;
    UInt8 result, status, data8;
    UInt32 data32;
    UInt8 bytes[32];
} SMCKeyData;

enum { kSMCHandleYPCEvent = 2, kSMCReadKey = 5, kSMCGetKeyFromIndex = 8, kSMCGetKeyInfo = 9 };

static io_connect_t gSMC = 0;

static UInt32 fourcc(const char *s) { return ((UInt32)s[0] << 24) | ((UInt32)s[1] << 16) | ((UInt32)s[2] << 8) | (UInt32)s[3]; }
static NSString *fourccStr(UInt32 v) {
    char s[5] = { (char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v, 0 };
    return [NSString stringWithCString:s encoding:NSASCIIStringEncoding] ?: @"????";
}

static BOOL smcOpen(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) return NO;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &gSMC);
    IOObjectRelease(svc);
    return kr == KERN_SUCCESS;
}

static BOOL smcCall(SMCKeyData *in, SMCKeyData *out) {
    size_t outSize = sizeof(SMCKeyData);
    return IOConnectCallStructMethod(gSMC, kSMCHandleYPCEvent, in, sizeof(SMCKeyData), out, &outSize) == KERN_SUCCESS
        && out->result == 0;
}

static NSMutableDictionary<NSNumber *, NSValue *> *gKeyInfoCache;

static BOOL smcKeyInfo(UInt32 key, SMCKeyInfo *info) {
    NSValue *cached = gKeyInfoCache[@(key)];
    if (cached) { [cached getValue:info size:sizeof(SMCKeyInfo)]; return YES; }
    SMCKeyData in = {0}, out = {0};
    in.key = key; in.data8 = kSMCGetKeyInfo;
    if (!smcCall(&in, &out)) return NO;
    *info = out.keyInfo;
    gKeyInfoCache[@(key)] = [NSValue valueWithBytes:info objCType:@encode(SMCKeyInfo)];
    return YES;
}

static BOOL smcRead(UInt32 key, SMCKeyInfo *infoOut, UInt8 bytes[32]) {
    SMCKeyInfo info;
    if (!smcKeyInfo(key, &info)) return NO;
    SMCKeyData in = {0}, out = {0};
    in.key = key; in.keyInfo.dataSize = info.dataSize; in.data8 = kSMCReadKey;
    if (!smcCall(&in, &out)) return NO;
    memcpy(bytes, out.bytes, 32);
    if (infoOut) *infoOut = info;
    return YES;
}

// Decode the common numeric SMC types into a double. Returns NAN if unknown.
static double smcDecode(SMCKeyInfo info, const UInt8 *b) {
    UInt32 t = info.dataType;
    if (t == fourcc("flt ") && info.dataSize == 4) { float f; memcpy(&f, b, 4); return f; }
    if (t == fourcc("ui8 ")) return b[0];
    if (t == fourcc("ui16")) return (b[0] << 8) | b[1];
    if (t == fourcc("ui32")) return ((UInt32)b[0] << 24) | ((UInt32)b[1] << 16) | ((UInt32)b[2] << 8) | b[3];
    if (t == fourcc("sp78")) return (SInt16)((b[0] << 8) | b[1]) / 256.0;
    if (t == fourcc("fpe2")) return ((b[0] << 8) | b[1]) / 4.0;
    if (t == fourcc("sp87")) return (SInt16)((b[0] << 8) | b[1]) / 128.0;
    if (t == fourcc("sp4b")) return (SInt16)((b[0] << 8) | b[1]) / 2048.0;
    if (t == fourcc("sp5a")) return (SInt16)((b[0] << 8) | b[1]) / 1024.0;
    if (t == fourcc("sp96")) return (SInt16)((b[0] << 8) | b[1]) / 64.0;
    if (t == fourcc("ioft") && info.dataSize == 8) { UInt64 v; memcpy(&v, b, 8); return v / 65536.0; }
    return NAN;
}

static double smcValue(const char *key) {
    SMCKeyInfo info; UInt8 b[32];
    if (!smcRead(fourcc(key), &info, b)) return NAN;
    return smcDecode(info, b);
}

static NSArray<NSString *> *smcAllKeys(void) {
    UInt8 b[32]; SMCKeyInfo info;
    if (!smcRead(fourcc("#KEY"), &info, b)) return @[];
    UInt32 count = ((UInt32)b[0] << 24) | ((UInt32)b[1] << 16) | ((UInt32)b[2] << 8) | b[3];
    NSMutableArray *keys = [NSMutableArray arrayWithCapacity:count];
    for (UInt32 i = 0; i < count; i++) {
        SMCKeyData in = {0}, out = {0};
        in.data8 = kSMCGetKeyFromIndex; in.data32 = i;
        if (smcCall(&in, &out)) [keys addObject:fourccStr(out.key)];
    }
    return keys;
}

// Temperature keys worth sampling, discovered once at startup.
static NSArray<NSString *> *gTempKeys;

static NSString * _Nullable tempGroup(NSString *k) {
    // Apple Silicon naming: Tp = P-core cluster, Te = E-core cluster, Tg = GPU,
    // TB = battery, TH = SSD, TW = wireless. Everything else is kept raw only.
    if ([k hasPrefix:@"Tp"] || [k hasPrefix:@"Te"]) return @"cpu";
    if ([k hasPrefix:@"Tg"]) return @"gpu";
    if ([k hasPrefix:@"TB"]) return @"battery";
    if ([k hasPrefix:@"TH"]) return @"ssd";
    if ([k hasPrefix:@"TW"]) return @"wireless";
    return nil;
}

static void discoverTempKeys(void) {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSString *k in smcAllKeys()) {
        if (![k hasPrefix:@"T"] || !tempGroup(k)) continue; // only sensors we summarize
        double v = smcValue(k.UTF8String);
        if (isnan(v) || v < 10 || v > 125) continue; // skip unpopulated/bogus sensors
        if (fabs(v - 40.0) < 0.25) continue;          // M4 reports idle placeholders as exactly 40.0
        [keys addObject:k];
    }
    gTempKeys = keys;
}

static id num(double v) { return (isnan(v) || isinf(v)) ? [NSNull null] : @(round(v * 100) / 100); }

static NSDictionary *summarize(NSArray<NSNumber *> *vals) {
    if (!vals.count) return nil;
    double sum = 0, mx = -1e9;
    for (NSNumber *n in vals) { sum += n.doubleValue; mx = MAX(mx, n.doubleValue); }
    return @{ @"avg": num(sum / vals.count), @"max": num(mx), @"count": @(vals.count) };
}

static NSDictionary *sampleThermals(void) {
    NSMutableDictionary<NSString *, NSMutableArray *> *groups = [NSMutableDictionary dictionary];
    NSMutableDictionary *raw = [NSMutableDictionary dictionary];
    for (NSString *k in gTempKeys) {
        double v = smcValue(k.UTF8String);
        if (isnan(v) || v < 10 || v > 125 || fabs(v - 40.0) < 0.25) continue;
        raw[k] = num(v);
        NSString *g = tempGroup(k);
        if (!g) continue;
        if (!groups[g]) groups[g] = [NSMutableArray array];
        [groups[g] addObject:@(v)];
    }
    NSMutableDictionary *summary = [NSMutableDictionary dictionary];
    for (NSString *g in groups) summary[g] = summarize(groups[g]);
    return @{ @"groups": summary, @"sensors": raw };
}

static NSArray *sampleFans(void) {
    double n = smcValue("FNum");
    if (isnan(n)) return @[];
    NSMutableArray *fans = [NSMutableArray array];
    for (int i = 0; i < (int)n; i++) {
        char k[5];
        snprintf(k, 5, "F%dAc", i); double ac = smcValue(k);
        snprintf(k, 5, "F%dMn", i); double mn = smcValue(k);
        snprintf(k, 5, "F%dMx", i); double mx = smcValue(k);
        snprintf(k, 5, "F%dTg", i); double tg = smcValue(k);
        [fans addObject:@{ @"id": @(i), @"rpm": num(ac), @"min": num(mn), @"max": num(mx), @"target": num(tg) }];
    }
    return fans;
}

static NSDictionary *samplePower(void) {
    // System total, and DC-in. Keys vary by model; missing ones come back null.
    return @{ @"system": num(smcValue("PSTR")), @"dcIn": num(smcValue("PDTR")) };
}

// ---------------------------------------------------------------- CPU ----

static processor_info_array_t gPrevCpu = NULL;
static mach_msg_type_number_t gPrevCpuCount = 0;
static NSArray<NSString *> *gCoreTypes; // "P" / "E" per logical cpu

static void discoverCoreTypes(natural_t ncpu) {
    NSMutableArray *types = [NSMutableArray array];
    for (natural_t i = 0; i < ncpu; i++) [types addObject:@"?"];
    io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus");
    if (cpus) {
        io_iterator_t children;
        if (IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &children) == KERN_SUCCESS) {
            io_registry_entry_t c;
            while ((c = IOIteratorNext(children))) {
                CFTypeRef cluster = IORegistryEntryCreateCFProperty(c, CFSTR("cluster-type"), kCFAllocatorDefault, 0);
                CFTypeRef reg = IORegistryEntryCreateCFProperty(c, CFSTR("logical-cpu-id"), kCFAllocatorDefault, 0);
                long idx = -1;
                if (reg && CFGetTypeID(reg) == CFNumberGetTypeID()) CFNumberGetValue(reg, kCFNumberLongType, &idx);
                else if (reg && CFGetTypeID(reg) == CFDataGetTypeID()) { UInt32 v = 0; memcpy(&v, CFDataGetBytePtr(reg), MIN(4, CFDataGetLength(reg))); idx = v; }
                else { io_name_t name; if (IORegistryEntryGetName(c, name) == KERN_SUCCESS && !strncmp(name, "cpu", 3)) idx = atol(name + 3); }
                if (cluster && CFGetTypeID(cluster) == CFDataGetTypeID() && idx >= 0 && idx < (long)ncpu) {
                    char t = ((const char *)CFDataGetBytePtr(cluster))[0];
                    types[idx] = [NSString stringWithFormat:@"%c", t];
                }
                if (cluster) CFRelease(cluster);
                if (reg) CFRelease(reg);
                IOObjectRelease(c);
            }
            IOObjectRelease(children);
        }
        IOObjectRelease(cpus);
    }
    gCoreTypes = types;
}

static NSDictionary *sampleCPU(void) {
    natural_t ncpu; processor_info_array_t info; mach_msg_type_number_t count;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &count) != KERN_SUCCESS) return @{};
    if (!gCoreTypes) discoverCoreTypes(ncpu);

    NSMutableArray *cores = [NSMutableArray array];
    double totUser = 0, totSys = 0, totAll = 0;
    for (natural_t i = 0; i < ncpu; i++) {
        integer_t *cur = &info[i * CPU_STATE_MAX];
        integer_t *prev = gPrevCpu ? &gPrevCpu[i * CPU_STATE_MAX] : NULL;
        double user = cur[CPU_STATE_USER] + cur[CPU_STATE_NICE] - (prev ? prev[CPU_STATE_USER] + prev[CPU_STATE_NICE] : 0);
        double sys = cur[CPU_STATE_SYSTEM] - (prev ? prev[CPU_STATE_SYSTEM] : 0);
        double idle = cur[CPU_STATE_IDLE] - (prev ? prev[CPU_STATE_IDLE] : 0);
        double all = user + sys + idle;
        totUser += user; totSys += sys; totAll += all;
        [cores addObject:@{ @"id": @(i), @"type": gCoreTypes[i], @"usage": num(all > 0 ? (user + sys) / all * 100 : 0) }];
    }
    if (gPrevCpu) vm_deallocate(mach_task_self(), (vm_address_t)gPrevCpu, gPrevCpuCount * sizeof(integer_t));
    gPrevCpu = info; gPrevCpuCount = count;

    double load[3] = {0};
    getloadavg(load, 3);
    return @{
        @"usage": num(totAll > 0 ? (totUser + totSys) / totAll * 100 : 0),
        @"user": num(totAll > 0 ? totUser / totAll * 100 : 0),
        @"system": num(totAll > 0 ? totSys / totAll * 100 : 0),
        @"cores": cores,
        @"loadAvg": @[ num(load[0]), num(load[1]), num(load[2]) ],
    };
}

// ------------------------------------------------------------- Memory ----

static NSDictionary *sampleMemory(void) {
    vm_statistics64_data_t vm; mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt);
    vm_size_t page; host_page_size(mach_host_self(), &page);
    uint64_t total = 0; size_t sz = sizeof(total); sysctlbyname("hw.memsize", &total, &sz, NULL, 0);

    uint64_t app = ((uint64_t)vm.internal_page_count - vm.purgeable_count) * page;
    uint64_t wired = (uint64_t)vm.wire_count * page;
    uint64_t compressed = (uint64_t)vm.compressor_page_count * page;
    uint64_t cached = ((uint64_t)vm.external_page_count + vm.purgeable_count) * page;
    uint64_t used = app + wired + compressed;

    struct xsw_usage swap = {0}; sz = sizeof(swap); sysctlbyname("vm.swapusage", &swap, &sz, NULL, 0);
    int pressure = 0; sz = sizeof(pressure); sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &sz, NULL, 0);

    return @{
        @"total": @(total), @"used": @(used), @"app": @(app), @"wired": @(wired),
        @"compressed": @(compressed), @"cached": @(cached),
        @"free": @((uint64_t)(vm.free_count - vm.speculative_count) * page),
        @"swapUsed": @(swap.xsu_used), @"swapTotal": @(swap.xsu_total),
        @"pressure": pressure >= 4 ? @"critical" : pressure >= 2 ? @"warning" : @"normal",
    };
}

// ---------------------------------------------------------------- GPU ----

static NSDictionary *sampleGPU(void) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) != KERN_SUCCESS) return @{};
    NSDictionary *result = @{};
    io_registry_entry_t e;
    while ((e = IOIteratorNext(it))) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(e, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            NSDictionary *p = CFBridgingRelease(props);
            NSDictionary *stats = p[@"PerformanceStatistics"];
            if (stats) {
                result = @{
                    @"name": p[@"model"] ?: p[@"IOClass"] ?: @"GPU",
                    @"cores": p[@"gpu-core-count"] ?: [NSNull null],
                    @"usage": stats[@"Device Utilization %"] ?: [NSNull null],
                    @"renderer": stats[@"Renderer Utilization %"] ?: [NSNull null],
                    @"tiler": stats[@"Tiler Utilization %"] ?: [NSNull null],
                    @"memoryUsed": stats[@"In use system memory"] ?: [NSNull null],
                };
            }
        }
        IOObjectRelease(e);
        if (result.count) break;
    }
    IOObjectRelease(it);
    return result;
}

// ------------------------------------------------------------ Battery ----

static NSDictionary *sampleBattery(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (blob) {
        CFArrayRef list = IOPSCopyPowerSourcesList(blob);
        if (list) {
            for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
                NSDictionary *d = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(list, i));
                if (![d[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType]) continue;
                out[@"present"] = @YES;
                out[@"percent"] = d[@kIOPSCurrentCapacityKey] ?: [NSNull null];
                out[@"charging"] = d[@kIOPSIsChargingKey] ?: @NO;
                out[@"source"] = d[@kIOPSPowerSourceStateKey] ?: [NSNull null];
                NSNumber *tte = d[@kIOPSTimeToEmptyKey], *ttf = d[@kIOPSTimeToFullChargeKey];
                out[@"minutesToEmpty"] = (tte && tte.intValue >= 0) ? tte : [NSNull null];
                out[@"minutesToFull"] = (ttf && ttf.intValue >= 0) ? ttf : [NSNull null];
            }
            CFRelease(list);
        }
        CFRelease(blob);
    }
    io_service_t sb = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (sb) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(sb, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            NSDictionary *p = CFBridgingRelease(props);
            NSDictionary *bd = p[@"BatteryData"];
            NSNumber *maxCap = p[@"NominalChargeCapacity"] ?: bd[@"NominalChargeCapacity"] ?: p[@"AppleRawMaxCapacity"] ?: bd[@"AppleRawMaxCapacity"];
            NSNumber *design = p[@"DesignCapacity"] ?: bd[@"DesignCapacity"];
            out[@"cycleCount"] = p[@"CycleCount"] ?: [NSNull null];
            out[@"health"] = (maxCap && design.doubleValue > 0) ? num(maxCap.doubleValue / design.doubleValue * 100) : [NSNull null];
            NSNumber *temp = p[@"Temperature"];
            out[@"temperature"] = temp ? num(temp.doubleValue / 100.0) : [NSNull null];
            NSNumber *volt = p[@"Voltage"], *amp = p[@"InstantAmperage"] ?: p[@"Amperage"];
            if (volt && amp) {
                // InstantAmperage is a signed 64-bit stored in an unsigned field.
                double a = (double)(SInt64)amp.longLongValue;
                out[@"watts"] = num(volt.doubleValue * a / 1e6);
            }
            NSDictionary *adapter = p[@"AdapterDetails"];
            out[@"adapterWatts"] = adapter[@"Watts"] ?: [NSNull null];
            out[@"externalConnected"] = p[@"ExternalConnected"] ?: @NO;
        }
        IOObjectRelease(sb);
    }
    if (!out[@"present"]) out[@"present"] = @NO;
    return out;
}

// ------------------------------------------------------- Disk & Network ----

static NSDictionary *sampleDiskSpace(void) {
    NSURL *root = [NSURL fileURLWithPath:@"/"];
    NSDictionary *v = [root resourceValuesForKeys:@[NSURLVolumeTotalCapacityKey, NSURLVolumeAvailableCapacityForImportantUsageKey, NSURLVolumeNameKey] error:nil];
    NSNumber *total = v[NSURLVolumeTotalCapacityKey], *avail = v[NSURLVolumeAvailableCapacityForImportantUsageKey];
    if (!total) return @{};
    return @{ @"name": v[NSURLVolumeNameKey] ?: @"Macintosh HD", @"total": total, @"free": avail ?: @0,
              @"used": @(total.unsignedLongLongValue - avail.unsignedLongLongValue) };
}

static void diskIOTotals(uint64_t *readBytes, uint64_t *writeBytes) {
    *readBytes = *writeBytes = 0;
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) != KERN_SUCCESS) return;
    io_registry_entry_t e;
    while ((e = IOIteratorNext(it))) {
        CFTypeRef s = IORegistryEntryCreateCFProperty(e, CFSTR("Statistics"), kCFAllocatorDefault, 0);
        if (s) {
            NSDictionary *d = CFBridgingRelease(s);
            *readBytes += [d[@"Bytes (Read)"] unsignedLongLongValue];
            *writeBytes += [d[@"Bytes (Write)"] unsignedLongLongValue];
        }
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
}

static void netTotals(uint64_t *inBytes, uint64_t *outBytes) {
    *inBytes = *outBytes = 0;
    int mib[] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) < 0) return;
    char *buf = malloc(len);
    if (sysctl(mib, 6, buf, &len, NULL, 0) < 0) { free(buf); return; }
    for (char *p = buf; p < buf + len;) {
        struct if_msghdr *ifm = (struct if_msghdr *)p;
        if (ifm->ifm_type == RTM_IFINFO2) {
            struct if_msghdr2 *if2 = (struct if_msghdr2 *)ifm;
            // Physical-ish interfaces only: skip loopback.
            if (if2->ifm_data.ifi_type != IFT_LOOP) {
                *inBytes += if2->ifm_data.ifi_ibytes;
                *outBytes += if2->ifm_data.ifi_obytes;
            }
        }
        p += ifm->ifm_msglen;
    }
    free(buf);
}

// --------------------------------------------------------------- main ----

static NSString *sysctlString(const char *name) {
    char buf[256]; size_t sz = sizeof(buf);
    if (sysctlbyname(name, buf, &sz, NULL, 0) != 0) return @"";
    return [NSString stringWithUTF8String:buf];
}

static NSDictionary *systemInfo(void) {
    struct timeval boot; size_t sz = sizeof(boot);
    sysctlbyname("kern.boottime", &boot, &sz, NULL, 0);
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    int p = 0, e = 0; sz = sizeof(int);
    sysctlbyname("hw.perflevel0.logicalcpu", &p, &sz, NULL, 0); sz = sizeof(int);
    sysctlbyname("hw.perflevel1.logicalcpu", &e, &sz, NULL, 0);
    return @{
        @"chip": sysctlString("machdep.cpu.brand_string"),
        @"model": sysctlString("hw.model"),
        @"hostname": NSHost.currentHost.localizedName ?: pi.hostName,
        @"osVersion": pi.operatingSystemVersionString,
        @"bootTime": @(boot.tv_sec),
        @"pCores": @(p), @"eCores": @(e),
    };
}

static NSString *thermalState(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: return @"nominal";
        case NSProcessInfoThermalStateFair: return @"fair";
        case NSProcessInfoThermalStateSerious: return @"serious";
        case NSProcessInfoThermalStateCritical: return @"critical";
    }
    return @"unknown";
}

static void emit(id obj) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    fwrite(d.bytes, 1, d.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        double interval = 1.0; BOOL once = NO, dumpKeys = NO;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--once")) once = YES;
            else if (!strcmp(argv[i], "--keys")) dumpKeys = YES;
            else if (!strcmp(argv[i], "-i") && i + 1 < argc) interval = MAX(0.25, atof(argv[++i]));
        }
        gKeyInfoCache = [NSMutableDictionary dictionary];
        BOOL haveSMC = smcOpen();

        if (dumpKeys) {
            if (!haveSMC) { fprintf(stderr, "cannot open AppleSMC\n"); return 1; }
            for (NSString *k in smcAllKeys()) {
                SMCKeyInfo info; UInt8 b[32];
                if (!smcRead(fourcc(k.UTF8String), &info, b)) continue;
                printf("%s  %s  %u  %g\n", k.UTF8String, fourccStr(info.dataType).UTF8String, info.dataSize, smcDecode(info, b));
            }
            return 0;
        }

        if (haveSMC) discoverTempKeys();
        emit(@{ @"type": @"info", @"system": systemInfo(), @"smc": @(haveSMC), @"tempSensors": @(gTempKeys.count) });

        sampleCPU(); // prime the CPU delta
        uint64_t prevR, prevW, prevIn, prevOut;
        diskIOTotals(&prevR, &prevW); netTotals(&prevIn, &prevOut);
        CFAbsoluteTime prevT = CFAbsoluteTimeGetCurrent();
        [NSThread sleepForTimeInterval:once ? 0.5 : interval];

        while (1) {
            @autoreleasepool {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                double dt = MAX(0.001, now - prevT); prevT = now;
                uint64_t r, w, in, outB;
                diskIOTotals(&r, &w); netTotals(&in, &outB);
                NSDictionary *disk = [sampleDiskSpace() mutableCopy];
                NSMutableDictionary *d = [disk mutableCopy];
                d[@"readRate"] = num((r >= prevR ? r - prevR : 0) / dt);
                d[@"writeRate"] = num((w >= prevW ? w - prevW : 0) / dt);
                NSDictionary *net = @{ @"inRate": num((in >= prevIn ? in - prevIn : 0) / dt),
                                       @"outRate": num((outB >= prevOut ? outB - prevOut : 0) / dt),
                                       @"inTotal": @(in), @"outTotal": @(outB) };
                prevR = r; prevW = w; prevIn = in; prevOut = outB;

                emit(@{
                    @"type": @"sample",
                    @"time": @((long long)([NSDate date].timeIntervalSince1970 * 1000)),
                    @"cpu": sampleCPU(),
                    @"memory": sampleMemory(),
                    @"gpu": sampleGPU(),
                    @"thermals": haveSMC ? sampleThermals() : @{},
                    @"thermalState": thermalState(),
                    @"fans": haveSMC ? sampleFans() : @[],
                    @"power": haveSMC ? samplePower() : @{},
                    @"battery": sampleBattery(),
                    @"disk": d,
                    @"network": net,
                });
            }
            if (once) break;
            [NSThread sleepForTimeInterval:interval];
        }
    }
    return 0;
}
