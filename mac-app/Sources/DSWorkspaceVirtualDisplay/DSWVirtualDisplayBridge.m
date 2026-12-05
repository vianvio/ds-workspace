#import "DSWVirtualDisplayBridge.h"
#import <objc/runtime.h>

// Forward declarations of Apple's private CoreGraphics Virtual Display classes.
// Verified present in CoreGraphics on macOS 13 through macOS 26 (darwin 25.6).
@interface CGVirtualDisplayMode : NSObject
@property (nonatomic, readonly) unsigned int width;
@property (nonatomic, readonly) unsigned int height;
@property (nonatomic, readonly) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, strong) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic) unsigned int rotation;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation DSWVirtualDisplayHandle {
    id _display; // Strong ref keeps the macOS virtual display alive
    dispatch_queue_t _queue;
}

- (nullable instancetype)initWithName:(NSString *)name
                            serialNum:(uint32_t)serialNum
                                width:(NSUInteger)width
                               height:(NSUInteger)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI {
    self = [super init];
    if (!self) return nil;

    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    Class displayCls = NSClassFromString(@"CGVirtualDisplay");
    if (!descCls || !modeCls || !settingsCls || !displayCls) {
        return nil;
    }

    _queue = dispatch_queue_create("dev.dsworkspace.virtualdisplay", DISPATCH_QUEUE_SERIAL);
    _name = [name copy];
    _width = width;
    _height = height;
    _hiDPI = hiDPI;

    unsigned int maxW = (unsigned int)(hiDPI ? width * 2 : width);
    unsigned int maxH = (unsigned int)(hiDPI ? height * 2 : height);

    CGVirtualDisplayDescriptor *desc = [[descCls alloc] init];
    desc.name = name;
    desc.vendorID = 0xD501;
    desc.productID = 0x0100 + (serialNum & 0xFF);
    desc.serialNum = serialNum;
    desc.maxPixelsWide = maxW;
    desc.maxPixelsHigh = maxH;
    // Ergonomic 27-inch 16:9 virtual monitor physical dimensions
    desc.sizeInMillimeters = CGSizeMake(597.0, 336.0);
    // Standard sRGB / Rec.709 color primaries
    desc.redPrimary = CGPointMake(0.6400, 0.3300);
    desc.greenPrimary = CGPointMake(0.3000, 0.6000);
    desc.bluePrimary = CGPointMake(0.1500, 0.0600);
    desc.whitePoint = CGPointMake(0.3127, 0.3290);
    desc.queue = _queue;
    desc.terminationHandler = ^(id disp, id err) {
        (void)disp;
        (void)err;
    };

    CGVirtualDisplay *vd = [[displayCls alloc] initWithDescriptor:desc];
    if (!vd || vd.displayID == 0) {
        return nil;
    }

    NSMutableArray *modes = [NSMutableArray array];
    [modes addObject:[[modeCls alloc] initWithWidth:(unsigned int)width
                                             height:(unsigned int)height
                                        refreshRate:refreshRate]];
    if (hiDPI) {
        [modes addObject:[[modeCls alloc] initWithWidth:(unsigned int)(width * 2)
                                                 height:(unsigned int)(height * 2)
                                            refreshRate:refreshRate]];
    }

    CGVirtualDisplaySettings *settings = [[settingsCls alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.rotation = 0;
    settings.modes = modes;

    if (![vd applySettings:settings]) {
        return nil;
    }

    _display = vd;
    _displayID = vd.displayID;
    return self;
}

- (void)invalidate {
    _display = nil;
    _displayID = 0;
}

- (void)dealloc {
    [self invalidate];
}

@end
