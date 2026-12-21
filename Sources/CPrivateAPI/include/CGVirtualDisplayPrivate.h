// CGVirtualDisplayPrivate.h - Forward declarations for CoreGraphics private API
// These classes exist in CoreGraphics.framework but aren't in public headers.
// Public Quartz configures mirrors but cannot create their virtual sources.
// Weak imports allow direct displays to keep working if these classes disappear.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>

// There is no public Apple Silicon DDC/CI transport. These wrappers disable
// brightness and fall back to generic display names if a service is unavailable.
typedef CFTypeRef IOAVService;
IOAVService _Nullable FHCreateAVService(io_service_t service);
IOReturn FHWriteI2C(IOAVService _Nonnull service, uint32_t chipAddress, uint32_t dataAddress,
                    void * _Nullable inputBuffer, uint32_t inputBufferSize);
CFDictionaryRef _Nullable FHCreateDisplayInfo(CGDirectDisplayID display);
BOOL FHVirtualDisplayAvailable(BOOL usesTransferFunction);

NS_ASSUME_NONNULL_BEGIN

__attribute__((weak_import))
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h
                  refreshRate:(double)hz;
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h
                  refreshRate:(double)hz transferFunction:(unsigned int)tf;
@end

__attribute__((weak_import))
@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNumber;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (retain, nonatomic) dispatch_queue_t queue;
@end

__attribute__((weak_import))
@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic) unsigned int rotation;
@end

__attribute__((weak_import))
@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
// Returns nil when WindowServer refuses the descriptor.
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)desc;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

NS_ASSUME_NONNULL_END
