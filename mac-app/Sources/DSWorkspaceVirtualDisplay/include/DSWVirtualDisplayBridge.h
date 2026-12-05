#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Managed wrapper around macOS CoreGraphics private `CGVirtualDisplay` API.
/// Creates a genuine headless extended display that macOS renders into via WindowServer
/// and ScreenCaptureKit can capture at 60 FPS with zero physical dongle.
@interface DSWVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) BOOL hiDPI;
@property (nonatomic, copy, readonly) NSString *name;

- (nullable instancetype)initWithName:(NSString *)name
                            serialNum:(uint32_t)serialNum
                                width:(NSUInteger)width
                               height:(NSUInteger)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI;

/// Tears down the virtual display cleanly so macOS immediately removes it.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
