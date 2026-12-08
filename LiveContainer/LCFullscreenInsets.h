#import <UIKit/UIKit.h>

// A named Darwin notification carries the current fullscreen insets in its
// 64-bit state. Each edge is represented in 1/256-point units.
static inline uint64_t LCPackFullscreenInsets(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    const CGFloat edges[] = {insets.top, insets.left, insets.bottom, insets.right};
    uint64_t state = (uint64_t)orientation & 7;
    for (NSUInteger i = 0; i < 4; i++) {
        uint64_t edge = (uint64_t)round(MIN(32767, MAX(0, edges[i] * 256)));
        state |= edge << (3 + 15 * i);
    }
    return state;
}

static inline UIEdgeInsets LCUnpackFullscreenInsets(uint64_t state) {
    return UIEdgeInsetsMake(((state >> 3) & 32767) / 256.0,
                            ((state >> 18) & 32767) / 256.0,
                            ((state >> 33) & 32767) / 256.0,
                            ((state >> 48) & 32767) / 256.0);
}
