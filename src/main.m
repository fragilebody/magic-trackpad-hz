#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOMessage.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <dlfcn.h>
#import <signal.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#define MT_SCAN_RATE_REPORT_ID 0x99
#define DEFAULT_INTERVAL_US    7500
#define MIN_INTERVAL_US        1000
#define MAX_INTERVAL_US        15000

typedef void *MTDeviceRef;
typedef CFArrayRef (*MTDeviceCreateListFn)(void);
typedef bool (*MTDeviceIsBuiltInFn)(MTDeviceRef);
typedef int (*MTDeviceGetDeviceIDFn)(MTDeviceRef, uint64_t *);
typedef io_service_t (*MTDeviceGetServiceFn)(MTDeviceRef);
typedef int (*MTDeviceGetReportFn)(MTDeviceRef, int, void *, int, int *);
typedef int (*MTDeviceSetReportFn)(MTDeviceRef, int, void *, int);

static MTDeviceCreateListFn pMTDeviceCreateList;
static MTDeviceIsBuiltInFn  pMTDeviceIsBuiltIn;
static MTDeviceGetDeviceIDFn pMTDeviceGetDeviceID;
static MTDeviceGetServiceFn pMTDeviceGetService;
static MTDeviceGetReportFn  pMTDeviceGetReport;
static MTDeviceSetReportFn  pMTDeviceSetReport;

static uint16_t gTargetUs = DEFAULT_INTERVAL_US;
static bool gVerbose = false;
static dispatch_queue_t gWorkQueue = NULL;
static uint64_t gApplyGeneration = 0;

static io_connect_t gRootPowerPort = IO_OBJECT_NULL;
static IONotificationPortRef gMatchNotifyPort = NULL;
static IONotificationPortRef gPowerNotifyPort = NULL;
static io_iterator_t gAddedIter = IO_OBJECT_NULL;
static io_object_t gPowerNotifier = IO_OBJECT_NULL;

static bool loadMultitouchFramework(void) {
    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport",
        RTLD_LAZY
    );
    if (!handle) {
        fprintf(stderr, "error: failed to load MultitouchSupport.framework: %s\n", dlerror());
        return false;
    }

    pMTDeviceCreateList  = (MTDeviceCreateListFn)dlsym(handle, "MTDeviceCreateList");
    pMTDeviceIsBuiltIn   = (MTDeviceIsBuiltInFn)dlsym(handle, "MTDeviceIsBuiltIn");
    pMTDeviceGetDeviceID = (MTDeviceGetDeviceIDFn)dlsym(handle, "MTDeviceGetDeviceID");
    pMTDeviceGetService  = (MTDeviceGetServiceFn)dlsym(handle, "MTDeviceGetService");
    pMTDeviceGetReport   = (MTDeviceGetReportFn)dlsym(handle, "MTDeviceGetReport");
    pMTDeviceSetReport   = (MTDeviceSetReportFn)dlsym(handle, "MTDeviceSetReport");

    if (!pMTDeviceCreateList || !pMTDeviceIsBuiltIn || !pMTDeviceGetReport || !pMTDeviceSetReport) {
        fprintf(stderr, "error: missing required MultitouchSupport symbols\n");
        return false;
    }
    return true;
}

static int readScanRateUs(MTDeviceRef dev, uint16_t *outUs) {
    uint8_t buf[64] = {0};
    int outLen = sizeof(buf);
    int ret = pMTDeviceGetReport(dev, MT_SCAN_RATE_REPORT_ID, buf, sizeof(buf), &outLen);
    if (ret != 0 || outLen < 2) {
        return ret != 0 ? ret : -1;
    }
    *outUs = (uint16_t)(buf[0] | ((uint16_t)buf[1] << 8));
    return 0;
}

static int writeScanRateUs(MTDeviceRef dev, uint16_t intervalUs) {
    uint8_t payload[2] = {
        (uint8_t)(intervalUs & 0xFF),
        (uint8_t)((intervalUs >> 8) & 0xFF),
    };
    return pMTDeviceSetReport(dev, MT_SCAN_RATE_REPORT_ID, payload, sizeof(payload));
}

static NSString *copyDeviceTransport(MTDeviceRef dev) {
    if (!pMTDeviceGetService) {
        return nil;
    }
    io_service_t svc = pMTDeviceGetService(dev);
    if (svc == IO_OBJECT_NULL) {
        return nil;
    }
    CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("Transport"), kCFAllocatorDefault, 0);
    if (!prop) {
        return nil;
    }
    NSString *result = nil;
    if (CFGetTypeID(prop) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)prop copy];
    }
    CFRelease(prop);
    return result;
}

static void printStatus(void) {
    CFArrayRef list = pMTDeviceCreateList();
    if (!list) {
        printf("No multitouch devices found.\n");
        return;
    }
    CFIndex count = CFArrayGetCount(list);
    if (count == 0) {
        printf("No multitouch devices found.\n");
        CFRelease(list);
        return;
    }
    for (CFIndex i = 0; i < count; i++) {
        MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(list, i);
        bool builtIn = pMTDeviceIsBuiltIn(dev);
        uint64_t devID = 0;
        if (pMTDeviceGetDeviceID) {
            pMTDeviceGetDeviceID(dev, &devID);
        }
        NSString *transport = copyDeviceTransport(dev) ?: @"unknown";
        if (builtIn) {
            printf("device 0x%llx (built-in, %s): skipped\n", devID, transport.UTF8String);
            continue;
        }
        uint16_t curUs = 0;
        int ret = readScanRateUs(dev, &curUs);
        if (ret == 0 && curUs > 0) {
            printf("device 0x%llx (external, %s): report 0x99 = %u us (%.2f Hz target)\n",
                   devID, transport.UTF8String, curUs, 1e6 / (double)curUs);
        } else {
            printf("device 0x%llx (external, %s): report 0x99 unsupported (0x%08x)\n",
                   devID, transport.UTF8String, (unsigned)ret);
        }
    }
    CFRelease(list);
}

static int applyOnce(const char *reason, bool alwaysLog) {
    CFArrayRef list = pMTDeviceCreateList();
    if (!list) {
        return 0;
    }

    int updated = 0;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(list, i);
        if (pMTDeviceIsBuiltIn(dev)) {
            continue;
        }

        NSString *transport = copyDeviceTransport(dev);
        if (transport && ![transport isEqualToString:@"USB"]) {
            if (alwaysLog || gVerbose) {
                printf("[%s] skipping non-USB device (%s)\n", reason, transport.UTF8String);
                fflush(stdout);
            }
            continue;
        }

        uint64_t devID = 0;
        if (pMTDeviceGetDeviceID) {
            pMTDeviceGetDeviceID(dev, &devID);
        }

        uint16_t beforeUs = 0;
        if (readScanRateUs(dev, &beforeUs) != 0) {
            continue;
        }

        if (beforeUs == gTargetUs) {
            if (alwaysLog || gVerbose) {
                printf("[%s] device 0x%llx already at %u us\n", reason, devID, beforeUs);
                fflush(stdout);
            }
            continue;
        }

        int sret = writeScanRateUs(dev, gTargetUs);
        uint16_t afterUs = 0;
        int gret = readScanRateUs(dev, &afterUs);
        if (sret == 0 && gret == 0) {
            updated++;
            printf("[%s] device 0x%llx: %u us -> %u us\n", reason, devID, beforeUs, afterUs);
            fflush(stdout);
        } else {
            fprintf(stderr, "[%s] device 0x%llx: set failed (set=0x%08x get=0x%08x)\n",
                    reason, devID, (unsigned)sret, (unsigned)gret);
        }
    }

    CFRelease(list);
    return updated;
}

// macOS HSTouchHIDService writes 15000 us shortly after a USB trackpad attaches or wakes.
// Schedule two coalesced passes (+500 ms and +2000 ms) so we win the race cleanly.
static void scheduleApply(const char *reason) {
    dispatch_async(gWorkQueue, ^{
        uint64_t gen = ++gApplyGeneration;
        const int64_t delaysMs[] = { 500, 2000 };
        for (size_t i = 0; i < sizeof(delaysMs) / sizeof(delaysMs[0]); i++) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, delaysMs[i] * NSEC_PER_MSEC),
                gWorkQueue,
                ^{
                    if (gen != gApplyGeneration) {
                        return;
                    }
                    applyOnce(reason, false);
                }
            );
        }
    });
}

static void onDeviceMatched(void *refCon, io_iterator_t iter) {
    (void)refCon;
    bool sawAny = false;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        sawAny = true;
        IOObjectRelease(service);
    }
    if (sawAny) {
        scheduleApply("attach");
    }
}

static void onPowerMessage(void *refCon, io_service_t service, natural_t msgType, void *msgArg) {
    (void)refCon;
    (void)service;
    switch (msgType) {
        case kIOMessageCanSystemSleep:
        case kIOMessageSystemWillSleep:
            IOAllowPowerChange(gRootPowerPort, (long)msgArg);
            break;
        case kIOMessageSystemHasPoweredOn:
            scheduleApply("wake");
            break;
        default:
            break;
    }
}

static void cleanupIOKit(void) {
    if (gAddedIter != IO_OBJECT_NULL) {
        IOObjectRelease(gAddedIter);
        gAddedIter = IO_OBJECT_NULL;
    }
    if (gMatchNotifyPort) {
        IONotificationPortDestroy(gMatchNotifyPort);
        gMatchNotifyPort = NULL;
    }
    if (gPowerNotifier != IO_OBJECT_NULL) {
        IODeregisterForSystemPower(&gPowerNotifier);
        gPowerNotifier = IO_OBJECT_NULL;
    }
    if (gPowerNotifyPort) {
        IONotificationPortDestroy(gPowerNotifyPort);
        gPowerNotifyPort = NULL;
    }
    if (gRootPowerPort != IO_OBJECT_NULL) {
        IOServiceClose(gRootPowerPort);
        gRootPowerPort = IO_OBJECT_NULL;
    }
}

static void printUsage(const char *prog) {
    fprintf(stderr,
        "Usage: %s [options]\n"
        "  --once              Apply once and exit\n"
        "  --status            Show current scan-rate report (0x99) and exit\n"
        "  -i, --interval US   Target scan interval in microseconds (default: %d, range: %d..%d)\n"
        "  -v, --verbose       Verbose logging\n"
        "  -h, --help          Show this help\n",
        prog, DEFAULT_INTERVAL_US, MIN_INTERVAL_US, MAX_INTERVAL_US
    );
}

int main(int argc, char **argv) {
    bool once = false;
    bool statusOnly = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--once") == 0) {
            once = true;
        } else if (strcmp(argv[i], "--status") == 0) {
            statusOnly = true;
        } else if (strcmp(argv[i], "-v") == 0 || strcmp(argv[i], "--verbose") == 0) {
            gVerbose = true;
        } else if ((strcmp(argv[i], "-i") == 0 || strcmp(argv[i], "--interval") == 0) && i + 1 < argc) {
            long val = strtol(argv[++i], NULL, 10);
            if (val < MIN_INTERVAL_US || val > MAX_INTERVAL_US) {
                fprintf(stderr, "error: interval must be between %d and %d us\n",
                        MIN_INTERVAL_US, MAX_INTERVAL_US);
                return 1;
            }
            gTargetUs = (uint16_t)val;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            printUsage(argv[0]);
            return 0;
        } else {
            printUsage(argv[0]);
            return 1;
        }
    }

    if (!loadMultitouchFramework()) {
        return 1;
    }

    if (statusOnly) {
        printStatus();
        return 0;
    }

    if (once) {
        applyOnce("once", true);
        return 0;
    }

    gWorkQueue = dispatch_queue_create("com.fragilebody.magic-trackpad-hz", DISPATCH_QUEUE_SERIAL);

    // Watch for AppleMultitouchDevice attach events.
    gMatchNotifyPort = IONotificationPortCreate(kIOMainPortDefault);
    if (!gMatchNotifyPort) {
        fprintf(stderr, "error: failed to create IOKit notification port\n");
        return 1;
    }
    IONotificationPortSetDispatchQueue(gMatchNotifyPort, gWorkQueue);

    CFMutableDictionaryRef matching = IOServiceMatching("AppleMultitouchDevice");
    kern_return_t kr = IOServiceAddMatchingNotification(
        gMatchNotifyPort,
        kIOFirstMatchNotification,
        matching,
        onDeviceMatched,
        NULL,
        &gAddedIter
    );
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: IOServiceAddMatchingNotification failed: 0x%08x\n", kr);
        cleanupIOKit();
        return 1;
    }

    // Drain initial matching iterator and apply immediately.
    io_service_t service;
    while ((service = IOIteratorNext(gAddedIter)) != IO_OBJECT_NULL) {
        IOObjectRelease(service);
    }

    // Watch for system wake events.
    gRootPowerPort = IORegisterForSystemPower(NULL, &gPowerNotifyPort, onPowerMessage, &gPowerNotifier);
    if (gRootPowerPort != IO_OBJECT_NULL && gPowerNotifyPort) {
        IONotificationPortSetDispatchQueue(gPowerNotifyPort, gWorkQueue);
    }

    // Clean shutdown on SIGINT / SIGTERM.
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, gWorkQueue);
    dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, gWorkQueue);
    dispatch_block_t onStop = ^{
        cleanupIOKit();
        exit(0);
    };
    dispatch_source_set_event_handler(sigInt, onStop);
    dispatch_source_set_event_handler(sigTerm, onStop);
    dispatch_resume(sigInt);
    dispatch_resume(sigTerm);

    printf("magic-trackpad-hz running (target: %u us, Ctrl-C to stop)\n", gTargetUs);
    fflush(stdout);

    dispatch_async(gWorkQueue, ^{
        applyOnce("startup", true);
    });

    dispatch_main();
    return 0;
}
