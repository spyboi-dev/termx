// TXUSBProbe implementation. The IOKit prototypes are declared
// by hand: the SDK's IOKitLib.h marks most of this surface
// unavailable on iOS, but the framework exports the symbols
// (IOKit.tbd), so the probe declares what it calls and links
// -framework IOKit. Every call's result is logged; a failure at
// any step logs and moves on - the probe never crashes the app.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXUSBProbe.h"
#import "TXLog.h"
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdint.h>
#include <string.h>

typedef mach_port_t io_object_t;
typedef io_object_t io_service_t;
typedef io_object_t io_connect_t;
typedef io_object_t io_iterator_t;
typedef io_object_t io_registry_entry_t;
typedef char io_name_t[128];

extern const mach_port_t kIOMainPortDefault;
extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern kern_return_t IOServiceGetMatchingServices(mach_port_t mainPort,
                                                  CFDictionaryRef matching,
                                                  io_iterator_t *existing);
extern io_object_t IOIteratorNext(io_iterator_t iterator);
extern kern_return_t IOObjectRelease(io_object_t object);
extern boolean_t IOObjectIsEqualTo(io_object_t a, io_object_t b);
extern kern_return_t IOObjectGetClass(io_object_t object, io_name_t className);
extern kern_return_t IOServiceOpen(io_service_t service,
                                   task_port_t owningTask,
                                   uint32_t type,
                                   io_connect_t *connect);
extern kern_return_t IOServiceClose(io_connect_t connect);
extern CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry,
                                                 CFStringRef key,
                                                 CFAllocatorRef allocator,
                                                 uint32_t options);
extern kern_return_t IORegistryEntryGetParentEntry(io_registry_entry_t entry,
                                                   const char *plane,
                                                   io_registry_entry_t *parent);
extern kern_return_t IORegistryEntryGetName(io_registry_entry_t entry,
                                            io_name_t name);

static const char *TXUSBProbeKRName(kern_return_t kr) {
    switch (kr) {
        case 0: return "success";
        case (kern_return_t)0xe00002bc: return "kIOReturnError";
        case (kern_return_t)0xe00002be: return "kIOReturnNoResources";
        case (kern_return_t)0xe00002c0: return "kIOReturnNoDevice";
        case (kern_return_t)0xe00002c1: return "kIOReturnNotPrivileged";
        case (kern_return_t)0xe00002c2: return "kIOReturnBadArgument";
        case (kern_return_t)0xe00002c5: return "kIOReturnExclusiveAccess";
        case (kern_return_t)0xe00002c7: return "kIOReturnUnsupported";
        case (kern_return_t)0xe00002ca: return "kIOReturnIOError";
        case (kern_return_t)0xe00002cc: return "kIOReturnNotOpen";
        case (kern_return_t)0xe00002d4: return "kIOReturnBusy";
        case (kern_return_t)0xe00002d5: return "kIOReturnTimeout";
        case (kern_return_t)0xe00002d7: return "kIOReturnNotReady";
        case (kern_return_t)0xe00002d8: return "kIOReturnNotAttached";
        case (kern_return_t)0xe00002e0: return "kIOReturnNotPermitted";
        case (kern_return_t)0xe00002e1: return "kIOReturnNoPower";
        case (kern_return_t)0xe00002e7: return "kIOReturnDeviceError";
        case (kern_return_t)0xe00002f0: return "kIOReturnNotFound";
        case (kern_return_t)0xe00002f1: return "kIOReturnInvalid";
        default: return "unknown";
    }
}

// Registry number property, or -1 when absent or not a number.
static long long TXUSBProbeNumberProperty(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!value) return -1;
    long long result = -1;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        long long number = 0;
        if (CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, &number)) {
            result = number;
        }
    }
    CFRelease(value);
    return result;
}

// Collect every service matching a class name into a malloc'd
// array of retained io_service_t (caller releases each + frees).
// Returns the matching call's kern_return; count via outCount.
static kern_return_t TXUSBProbeMatchingServices(const char *className,
                                                io_service_t **outServices,
                                                unsigned int *outCount) {
    *outServices = NULL;
    *outCount = 0;
    CFMutableDictionaryRef matching = IOServiceMatching(className);
    if (!matching) return (kern_return_t)0xe00002c2;
    io_iterator_t iterator = MACH_PORT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault,
                                                    matching, &iterator);
    if (kr != KERN_SUCCESS) return kr;
    unsigned int capacity = 8, count = 0;
    io_service_t *services = malloc(sizeof(io_service_t) * capacity);
    if (!services) {
        IOObjectRelease(iterator);
        return (kern_return_t)0xe00002bd;
    }
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != MACH_PORT_NULL) {
        if (count == capacity) {
            capacity *= 2;
            io_service_t *grown = realloc(services, sizeof(io_service_t) * capacity);
            if (!grown) {
                IOObjectRelease(service);
                break;
            }
            services = grown;
        }
        services[count++] = service;
    }
    IOObjectRelease(iterator);
    *outServices = services;
    *outCount = count;
    return KERN_SUCCESS;
}

static void TXUSBProbeReleaseServices(io_service_t *services, unsigned int count) {
    if (!services) return;
    for (unsigned int i = 0; i < count; i++) IOObjectRelease(services[i]);
    free(services);
}

// Try IOServiceOpen at user-client types 0 and 1 (the family
// interprets the type; a wrong type answers BadArgument or
// Unsupported, which still proves the call reached newUserClient
// instead of dying at the sandbox gate). Logs every attempt,
// closes on success. Returns YES when any type opened.
static BOOL TXUSBProbeTryOpen(io_service_t service, const char *label, unsigned int index) {
    BOOL opened = NO;
    for (uint32_t type = 0; type <= 1 && !opened; type++) {
        io_connect_t connect = MACH_PORT_NULL;
        kern_return_t kr = IOServiceOpen(service, mach_task_self(), type, &connect);
        TXLogEngine(@"USB probe: %s[%u] IOServiceOpen type=%u kr=0x%08x (%s)",
                    label, index, type, kr, TXUSBProbeKRName(kr));
        if (kr == KERN_SUCCESS) {
            opened = YES;
            kern_return_t closeKR = IOServiceClose(connect);
            TXLogEngine(@"USB probe: %s[%u] IOServiceClose kr=0x%08x (%s)",
                        label, index, closeKR, TXUSBProbeKRName(closeKR));
        }
    }
    return opened;
}

static void TXUSBProbeRun(void) {
    TXLogEngine(@"USB probe: start (task=%u)", (unsigned int)mach_task_self());

    // Devices.
    io_service_t *devices = NULL;
    unsigned int deviceCount = 0;
    kern_return_t kr = TXUSBProbeMatchingServices("IOUSBHostDevice", &devices, &deviceCount);
    TXLogEngine(@"USB probe: IOUSBHostDevice matching kr=0x%08x (%s) count=%u",
                kr, TXUSBProbeKRName(kr), deviceCount);
    unsigned int deviceOpenOK = 0;
    for (unsigned int i = 0; i < deviceCount; i++) {
        io_name_t name = {0};
        io_name_t className = {0};
        IORegistryEntryGetName(devices[i], name);
        IOObjectGetClass(devices[i], className);
        long long vid = TXUSBProbeNumberProperty(devices[i], CFSTR("idVendor"));
        long long pid = TXUSBProbeNumberProperty(devices[i], CFSTR("idProduct"));
        long long devClass = TXUSBProbeNumberProperty(devices[i], CFSTR("bDeviceClass"));
        long long devSub = TXUSBProbeNumberProperty(devices[i], CFSTR("bDeviceSubClass"));
        long long devProto = TXUSBProbeNumberProperty(devices[i], CFSTR("bDeviceProtocol"));
        TXLogEngine(@"USB probe: device[%u] name=%s class=%s vid=0x%04llx pid=0x%04llx deviceClass=%lld/%lld/%lld",
                    i, name, className, vid, pid, devClass, devSub, devProto);
        if (TXUSBProbeTryOpen(devices[i], "device", i)) deviceOpenOK++;
    }

    // Interfaces under those devices: the bulk-transfer gate.
    io_service_t *interfaces = NULL;
    unsigned int interfaceCount = 0;
    kr = TXUSBProbeMatchingServices("IOUSBHostInterface", &interfaces, &interfaceCount);
    TXLogEngine(@"USB probe: IOUSBHostInterface matching kr=0x%08x (%s) count=%u",
                kr, TXUSBProbeKRName(kr), interfaceCount);
    // Pipes, counted per interface by parent match below.
    io_service_t *pipes = NULL;
    unsigned int pipeCount = 0;
    kern_return_t pipeKR = TXUSBProbeMatchingServices("IOUSBHostPipe", &pipes, &pipeCount);
    TXLogEngine(@"USB probe: IOUSBHostPipe matching kr=0x%08x (%s) count=%u",
                pipeKR, TXUSBProbeKRName(pipeKR), pipeCount);
    unsigned int interfaceOpenOK = 0;
    for (unsigned int i = 0; i < interfaceCount; i++) {
        long long ifaceNumber = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bInterfaceNumber"));
        long long altSetting = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bAlternateSetting"));
        long long ifaceClass = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bInterfaceClass"));
        long long ifaceSub = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bInterfaceSubClass"));
        long long ifaceProto = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bInterfaceProtocol"));
        long long numEndpoints = TXUSBProbeNumberProperty(interfaces[i], CFSTR("bNumEndpoints"));
        // Parent device (IOService plane), matched against the
        // device list so the log ties interfaces to devices.
        int parentDevice = -1;
        io_registry_entry_t parent = MACH_PORT_NULL;
        kern_return_t parentKR = IORegistryEntryGetParentEntry(interfaces[i],
                                                               "IOService", &parent);
        if (parentKR == KERN_SUCCESS) {
            for (unsigned int d = 0; d < deviceCount; d++) {
                if (IOObjectIsEqualTo(parent, devices[d])) {
                    parentDevice = (int)d;
                    break;
                }
            }
            IOObjectRelease(parent);
        }
        // Endpoint pipes parented to this interface.
        unsigned int ifacePipes = 0;
        for (unsigned int p = 0; p < pipeCount; p++) {
            io_registry_entry_t pipeParent = MACH_PORT_NULL;
            if (IORegistryEntryGetParentEntry(pipes[p], "IOService", &pipeParent) == KERN_SUCCESS) {
                if (IOObjectIsEqualTo(pipeParent, interfaces[i])) ifacePipes++;
                IOObjectRelease(pipeParent);
            }
        }
        TXLogEngine(@"USB probe: interface[%u] device=%d number=%lld alt=%lld class=%lld subclass=%lld protocol=%lld endpoints=%lld pipes=%u",
                    i, parentDevice, ifaceNumber, altSetting,
                    ifaceClass, ifaceSub, ifaceProto, numEndpoints, ifacePipes);
        if (TXUSBProbeTryOpen(interfaces[i], "interface", i)) interfaceOpenOK++;
    }
    TXUSBProbeReleaseServices(pipes, pipeCount);
    TXUSBProbeReleaseServices(interfaces, interfaceCount);

    // USB-C PD (HPM) services: the role-swap path a host-mode
    // switch would need. Class names vary by hardware; try the
    // known ones and log each.
    const char *hpmClasses[] = {"AppleHPMDevice", "AppleHPMInterface"};
    for (unsigned int c = 0; c < 2; c++) {
        io_service_t *hpm = NULL;
        unsigned int hpmCount = 0;
        kr = TXUSBProbeMatchingServices(hpmClasses[c], &hpm, &hpmCount);
        TXLogEngine(@"USB probe: %s matching kr=0x%08x (%s) count=%u",
                    hpmClasses[c], kr, TXUSBProbeKRName(kr), hpmCount);
        for (unsigned int i = 0; i < hpmCount; i++) {
            TXUSBProbeTryOpen(hpm[i], hpmClasses[c], i);
        }
        TXUSBProbeReleaseServices(hpm, hpmCount);
    }

    // Host controllers, for context (presence only).
    io_service_t *controllers = NULL;
    unsigned int controllerCount = 0;
    kr = TXUSBProbeMatchingServices("IOUSBHostController", &controllers, &controllerCount);
    TXLogEngine(@"USB probe: IOUSBHostController matching kr=0x%08x (%s) count=%u",
                kr, TXUSBProbeKRName(kr), controllerCount);
    TXUSBProbeReleaseServices(controllers, controllerCount);

    TXUSBProbeReleaseServices(devices, deviceCount);
    TXLogEngine(@"USB probe: done devices=%u deviceOpenOK=%u interfaces=%u interfaceOpenOK=%u",
                deviceCount, deviceOpenOK, interfaceCount, interfaceOpenOK);
    TXLogFlush();
}

@implementation TXUSBProbe

+ (void)runProbe {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        TXUSBProbeRun();
    });
}

+ (void)runProbeOnceAtStartup {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [self runProbe];
    });
}

@end
