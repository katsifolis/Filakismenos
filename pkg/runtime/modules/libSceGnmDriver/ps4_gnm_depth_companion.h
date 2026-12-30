// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef PS4_GNM_DEPTH_COMPANION_H
#define PS4_GNM_DEPTH_COMPANION_H

#import <Metal/Metal.h>
#include <stdint.h>

namespace ps4gnm {

// Whether a draw can change depth values: a write needs the depth test (Metal's depthWriteEnabled as
// MakeDepthStencilDescriptor sets it). A stencil test or write does not change them.
inline bool DepthValuesChange(bool depth_test, bool depth_write, bool cleared_on_load) {
    return (depth_test && depth_write) || cleared_on_load;
}

inline bool CompanionCurrent(bool made, uint64_t version, uint64_t source_version) {
    return made && version == source_version;
}

// A current companion is a separate allocation, not the guest depth surface it
// represents. Texture views of that companion must still count as attachments.
inline bool IndependentDepthCompanion(id<MTLTexture> companion, uint64_t version, uint64_t source_version,
                                      id<MTLTexture> depth,
                                      __unsafe_unretained id<MTLTexture> const (&color)[8]) {
    if (!CompanionCurrent(companion != nil, version, source_version)) return false;
    while (companion.parentTexture) companion = companion.parentTexture;
    auto aliases = [&](id<MTLTexture> attachment) {
        if (!attachment) return false;
        while (attachment.parentTexture) attachment = attachment.parentTexture;
        return companion == attachment;
    };
    if (aliases(depth)) return false;
    for (int i = 0; i < 8; ++i)
        if (aliases(color[i])) return false;
    return true;
}

// Whether shaders can read depth texture t itself as the R32Float image its copy is, through
// DepthValueView: reads, filtered samples and gathers return the same bits (depth_companion.mm compares
// them). Not Depth16Unorm, whose filtered values are rounded differently.
inline bool DepthReadsAsR32Float(id<MTLTexture> t) {
    const MTLPixelFormat f = t.pixelFormat;
    return (f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth32Float_Stencil8) &&
           t.textureType == MTLTextureType2D && t.mipmapLevelCount == 1;
}

// The depth values of t with the other channels of an R32Float image (0, 0, 1), which a depth format
// does not define.
inline id<MTLTexture> DepthValueView(id<MTLTexture> t) {
    return [t newTextureViewWithPixelFormat:t.pixelFormat
                                textureType:MTLTextureType2D
                                     levels:NSMakeRange(0, 1)
                                     slices:NSMakeRange(0, 1)
                                    swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleZero,
                                                                          MTLTextureSwizzleZero, MTLTextureSwizzleOne)];
}

} // namespace ps4gnm

#endif
