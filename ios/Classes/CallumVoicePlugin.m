#import "CallumVoicePlugin.h"
#if __has_include(<callum_voice/callum_voice-Swift.h>)
#import <callum_voice/callum_voice-Swift.h>
#else
#import "callum_voice-Swift.h"
#endif

@implementation CallumVoicePlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  [SwiftCallumVoicePlugin registerWithRegistrar:registrar];
}
@end
