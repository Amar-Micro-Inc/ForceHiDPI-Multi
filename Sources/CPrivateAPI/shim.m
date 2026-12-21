#import "CGVirtualDisplayPrivate.h"
#import <dlfcn.h>

// IOKit is a public dependency, but these specific symbols are optional.
extern IOAVService IOAVServiceCreateWithService(CFAllocatorRef, io_service_t) __attribute__((weak_import));
extern IOReturn IOAVServiceWriteI2C(IOAVService, uint32_t, uint32_t, void *, uint32_t) __attribute__((weak_import));

IOAVService FHCreateAVService(io_service_t service) {
    if (!IOAVServiceCreateWithService || !IOAVServiceWriteI2C) return NULL;
    return IOAVServiceCreateWithService(kCFAllocatorDefault, service);
}

IOReturn FHWriteI2C(IOAVService service, uint32_t chip, uint32_t address, void *buffer, uint32_t count) {
    if (!IOAVServiceWriteI2C) return kIOReturnUnsupported;
    return IOAVServiceWriteI2C(service, chip, address, buffer, count);
}

// Mirrored panels may have no NSScreen. Their port metadata lets us match
// the physical DDC service without relying on a localized display name.
CFDictionaryRef FHCreateDisplayInfo(CGDirectDisplayID display) {
    static CFDictionaryRef (*createInfo)(CGDirectDisplayID);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        if (handle) createInfo = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary");
    });
    return createInfo ? createInfo(display) : NULL;
}

BOOL FHVirtualDisplayAvailable(BOOL usesTransferFunction) {
    Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    Class display = NSClassFromString(@"CGVirtualDisplay");
    for (NSString *name in @[@"setVendorID:", @"setProductID:", @"setSerialNumber:", @"setName:", @"name",
                             @"setSizeInMillimeters:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:", @"setQueue:",
                             @"setRedPrimary:", @"setGreenPrimary:", @"setBluePrimary:", @"setWhitePoint:"]) {
        if (![descriptor instancesRespondToSelector:NSSelectorFromString(name)]) return NO;
    }
    SEL initializer = usesTransferFunction ? @selector(initWithWidth:height:refreshRate:transferFunction:)
                                          : @selector(initWithWidth:height:refreshRate:);
    return [mode instancesRespondToSelector:initializer] &&
           [settings instancesRespondToSelector:@selector(setHiDPI:)] &&
           [settings instancesRespondToSelector:@selector(setModes:)] &&
           [display instancesRespondToSelector:@selector(initWithDescriptor:)] &&
           [display instancesRespondToSelector:@selector(displayID)] &&
           [display instancesRespondToSelector:@selector(applySettings:)];
}
