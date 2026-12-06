// TXStartupShaderView - the startup screen's animated background:
// a 4x4 mesh gradient (Catmull-Rom bicubic colour interpolation
// with a bilinear point warp, computed in a Metal fragment shader)
// drifting on a 10 s cycle behind the setup column. It mirrors the
// OpenCode iOS startup window's MeshGradient (StartupBackground.swift):
// near-black base, soft teal/blue/indigo blooms whose mixes breathe,
// interior points drifting on offset sines, boundary anchored.
//
// Lifecycle: start/stop from the startup view controller's
// viewWillAppear/viewWillDisappear. The view also pauses itself
// while the app is inactive, and under Reduce Motion it renders one
// static frame (t = 0) instead of animating. If Metal is
// unavailable or the shader fails to compile, a static dark
// gradient stands in — never a crash, never blank white.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <MetalKit/MetalKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TXStartupShaderView : MTKView

// The view is on screen: begin (or resume) the animation, subject
// to the app being active and Reduce Motion being off.
- (void)start;
// The view left the screen: pause all GPU work.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
