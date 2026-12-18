#ifndef MEDLINK_RDP_PLUGIN_H_
#define MEDLINK_RDP_PLUGIN_H_

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_OSX
#import <FlutterMacOS/FlutterMacOS.h>
#else
#import <Flutter/Flutter.h>
#endif

/// Registers the `com.medlinkconnect/rdp_session` method channel and a Flutter
/// texture backed by the embedded FreeRDP engine.
@interface MedlinkRdpPlugin : NSObject <FlutterPlugin>
@end

#endif  // MEDLINK_RDP_PLUGIN_H_
