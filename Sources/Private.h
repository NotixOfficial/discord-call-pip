// Private.h (bridging header) - a private HIServices function (exported by HIServices.tbd):
// AX window → CGWindowID. Also used by Rectangle, yabai, Hammerspoon and others.
#import <ApplicationServices/ApplicationServices.h>

NS_ASSUME_NONNULL_BEGIN
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *outWindowID);
NS_ASSUME_NONNULL_END
