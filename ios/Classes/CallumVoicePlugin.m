#import "CallumVoicePlugin.h"
#if __has_include(<cloudfort_callum/cloudfort_callum-Swift.h>)
#import <cloudfort_callum/cloudfort_callum-Swift.h>
#else
#import "cloudfort_callum-Swift.h"
#endif

@implementation CallumVoicePlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  [SwiftCallumVoicePlugin registerWithRegistrar:registrar];
}
@end
