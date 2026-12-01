// Private.h (bridging header) - a private HIServices function (exported by HIServices.tbd):
// AX window → CGWindowID. Also used by Rectangle, yabai, Hammerspoon and others.
#import <ApplicationServices/ApplicationServices.h>
#include <stdlib.h>

NS_ASSUME_NONNULL_BEGIN
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *outWindowID);

// Public CoreGraphics API that Swift can't call directly (CGWindowListCreate is CF_SWIFT_UNAVAILABLE because its
// array holds plain CGWindowID values, not CF objects). Listing only the window IDs costs WindowServer a fraction of
// CGWindowListCopyWindowInfo, which describes every window; WindowScanner then describes only the windows it needs.

/// The IDs of the windows (front to back), without their descriptions.
static inline CFArrayRef _Nullable DPWindowListCopyIDs(CGWindowListOption option) CF_RETURNS_RETAINED {
    return CGWindowListCreate(option, kCGNullWindowID);
}

/// The window ID at index `i` of an array returned by DPWindowListCopyIDs.
static inline CGWindowID DPWindowListIDAtIndex(CFArrayRef list, CFIndex i) {
    return (CGWindowID)(uintptr_t)CFArrayGetValueAtIndex(list, i);
}

/// Descriptions (the same dictionaries as CGWindowListCopyWindowInfo) of just these windows, in the same order;
/// windows that no longer exist are left out.
static inline CFArrayRef _Nullable DPWindowListCopyDescriptions(const CGWindowID *ids, CFIndex count) CF_RETURNS_RETAINED {
    if (count <= 0) return NULL;
    const void **values = (const void **)malloc(sizeof(void *) * (size_t)count);
    if (values == NULL) return NULL;
    for (CFIndex i = 0; i < count; i++) values[i] = (const void *)(uintptr_t)ids[i];
    CFArrayRef idArray = CFArrayCreate(kCFAllocatorDefault, values, count, NULL);
    free(values);
    if (idArray == NULL) return NULL;
    CFArrayRef result = CGWindowListCreateDescriptionFromArray(idArray);
    CFRelease(idArray);
    return result;
}
NS_ASSUME_NONNULL_END
