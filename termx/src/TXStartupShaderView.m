// TXStartupShaderView - see the header.
//
// The mesh math mirrors StartupBackground.swift lines 53-104 in the
// OpenCode iOS shell: a 10 s cycle (t = elapsed * 2pi/10), interior
// point drifts sin(t + phase) * amount with the phases/amounts from
// lines 87-92, bloom mixes breathing +-0.08 on phases 0 / 2.1 / 4.2
// clamped to 0.05-0.95, dark mixes 0.52 (accent) / 0.62 (blue) /
// 0.58 (indigo). The base here is TermX's pure black and the accent
// is TermX teal (#2AB3A3, TXThemeAccentColor); blue is system blue
// (#0A84FF) and violet is system indigo (#5E5CE6), the hues
// StartupBackground blooms. Colour mixing is in sRGB component
// space, as in the SwiftUI original at these ratios.
//
// The shader is compiled at runtime with newLibraryWithSource:
// there is no metallib toolchain in the Linux build. Until the
// pipeline is ready the view is plain black; a compile failure (or
// no Metal device) swaps in a static dark gradient instead.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXStartupShaderView.h"
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>

// Uniforms shared with the fragment shader: the 4x4 colour grid and
// point offsets (row-major, offsets in UV units), plus the drawable
// size for the grain hash. 400 bytes, inside setFragmentBytes' 4 KB.
typedef struct {
    simd_float4 colors[16];
    simd_float2 offsets[16];
    simd_float2 drawableSize;
    simd_float2 padding;
} TXMeshUniforms;

static NSString *const TXMeshShaderSource =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"struct Uniforms { float4 colors[16]; float2 offsets[16]; float2 drawableSize; float2 padding; };\n"
    @"struct VOut { float4 pos [[position]]; float2 uv; };\n"
    @"vertex VOut tx_mesh_vertex(uint vid [[vertex_id]]) {\n"
    @"  float2 p = float2(float((vid << 1) & 2), float(vid & 2));\n"
    @"  VOut o;\n"
    @"  o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
    @"  o.uv = float2(p.x, 1.0 - p.y);\n"
    @"  return o;\n"
    @"}\n"
    @"static float4 crWeights(float t) {\n"
    @"  float t2 = t * t;\n"
    @"  float t3 = t2 * t;\n"
    @"  return float4(-0.5 * t3 + t2 - 0.5 * t,\n"
    @"                1.5 * t3 - 2.5 * t2 + 1.0,\n"
    @"                -1.5 * t3 + 2.0 * t2 + 0.5 * t,\n"
    @"                0.5 * t3 - 0.5 * t2);\n"
    @"}\n"
    @"static float2 warpOffset(float2 uv, constant Uniforms &u) {\n"
    @"  float2 g = clamp(uv, 0.0, 1.0) * 3.0;\n"
    @"  int2 i = min(int2(g), int2(2));\n"
    @"  float2 f = g - float2(i);\n"
    @"  float2 o00 = u.offsets[i.y * 4 + i.x];\n"
    @"  float2 o10 = u.offsets[i.y * 4 + i.x + 1];\n"
    @"  float2 o01 = u.offsets[(i.y + 1) * 4 + i.x];\n"
    @"  float2 o11 = u.offsets[(i.y + 1) * 4 + i.x + 1];\n"
    @"  return mix(mix(o00, o10, f.x), mix(o01, o11, f.x), f.y);\n"
    @"}\n"
    @"static float hash12(float2 p) {\n"
    @"  float3 p3 = fract(float3(p.xyx) * 0.1031);\n"
    @"  p3 += dot(p3, p3.yzx + 33.33);\n"
    @"  return fract((p3.x + p3.y) * p3.z);\n"
    @"}\n"
    @"fragment float4 tx_mesh_fragment(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {\n"
    @"  float2 uv = clamp(in.uv, 0.0, 1.0);\n"
    @"  float2 uvw = clamp(uv - warpOffset(uv, u), 0.0, 1.0);\n"
    @"  float2 g = uvw * 3.0;\n"
    @"  int2 base = int2(floor(g));\n"
    @"  float2 f = g - float2(base);\n"
    @"  float4 wx = crWeights(f.x);\n"
    @"  float4 wy = crWeights(f.y);\n"
    @"  float3 col = float3(0.0);\n"
    @"  for (int j = 0; j < 4; j++) {\n"
    @"    int y = clamp(base.y + j - 1, 0, 3);\n"
    @"    float3 rowCol = float3(0.0);\n"
    @"    for (int i = 0; i < 4; i++) {\n"
    @"      int x = clamp(base.x + i - 1, 0, 3);\n"
    @"      rowCol += u.colors[y * 4 + x].rgb * wx[i];\n"
    @"    }\n"
    @"    col += rowCol * wy[j];\n"
    @"  }\n"
    @"  col = clamp(col, 0.0, 1.0);\n"
    @"  float grain = (hash12(floor(uv * u.drawableSize)) - 0.5) * 0.016;\n"
    @"  col += grain;\n"
    @"  return float4(clamp(col, 0.0, 1.0), 1.0);\n"
    @"}\n";

@interface TXStartupShaderView () <MTKViewDelegate>
@end

@implementation TXStartupShaderView {
    id<MTLCommandQueue> _commandQueue;
    id<MTLRenderPipelineState> _pipelineState;
    CAGradientLayer *_fallbackLayer;
    CFTimeInterval _startTime;
    BOOL _visible;
    BOOL _appActive;
    BOOL _reduceMotion;
    BOOL _metalFailed;
}

- (instancetype)initWithFrame:(CGRect)frame {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self = [super initWithFrame:frame device:device];
    if (!self) return nil;
    self.opaque = YES;
    self.backgroundColor = [UIColor blackColor];
    self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.clearColor = MTLClearColorMake(0, 0, 0, 1);
    self.preferredFramesPerSecond = 30;
    self.userInteractionEnabled = NO;
    self.delegate = self;
    self.paused = YES;
    self.enableSetNeedsDisplay = NO;
    _startTime = CACurrentMediaTime();
    _appActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
    _reduceMotion = UIAccessibilityIsReduceMotionEnabled();

    // Static fallback for no-Metal / compile-failure: black into a
    // very dark grey, so the screen keeps a hint of depth and never
    // flashes white. Hidden while the shader path is alive.
    _fallbackLayer = [CAGradientLayer layer];
    _fallbackLayer.colors = @[(id)[UIColor blackColor].CGColor,
                              (id)[UIColor colorWithWhite:0.07 alpha:1.0].CGColor];
    _fallbackLayer.startPoint = CGPointMake(0.5, 0);
    _fallbackLayer.endPoint = CGPointMake(0.5, 1);
    _fallbackLayer.hidden = YES;
    [self.layer addSublayer:_fallbackLayer];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(tx_appWillResignActive)
                   name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(tx_appDidBecomeActive)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(tx_reduceMotionChanged)
                   name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];

    if (!device) {
        [self tx_metalUnavailable];
        return self;
    }
    _commandQueue = [device newCommandQueue];
    if (!_commandQueue) {
        [self tx_metalUnavailable];
        return self;
    }
    [self tx_compilePipelineWithDevice:device];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _fallbackLayer.frame = self.bounds;
    // A resize under Reduce Motion needs its one static frame
    // redrawn at the new size.
    if (_reduceMotion && _pipelineState) {
        [self setNeedsDisplay];
    }
}

#pragma mark - Lifecycle

- (void)start {
    _visible = YES;
    [self tx_updatePaused];
}

- (void)stop {
    _visible = NO;
    [self tx_updatePaused];
}

- (void)tx_appWillResignActive {
    _appActive = NO;
    [self tx_updatePaused];
}

- (void)tx_appDidBecomeActive {
    _appActive = YES;
    [self tx_updatePaused];
}

- (void)tx_reduceMotionChanged {
    _reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    if (!_reduceMotion) {
        // Resume the drift from the static frame's pose instead of
        // jumping ahead by however long Reduce Motion was on.
        _startTime = CACurrentMediaTime();
    }
    [self tx_updatePaused];
}

- (void)tx_updatePaused {
    if (_metalFailed) {
        self.paused = YES;
        self.enableSetNeedsDisplay = NO;
        return;
    }
    self.enableSetNeedsDisplay = _reduceMotion;
    BOOL animate = _visible && _appActive && !_reduceMotion && _pipelineState != nil;
    self.paused = !animate;
    if (_reduceMotion && _pipelineState) {
        [self setNeedsDisplay];
    }
}

#pragma mark - Pipeline

- (void)tx_metalUnavailable {
    _metalFailed = YES;
    _fallbackLayer.hidden = NO;
    self.paused = YES;
    self.enableSetNeedsDisplay = NO;
}

- (void)tx_compilePipelineWithDevice:(id<MTLDevice>)device {
    __weak typeof(self) weakSelf = self;
    [device newLibraryWithSource:TXMeshShaderSource
                         options:nil
               completionHandler:^(id<MTLLibrary> _Nullable library, NSError *_Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!library) {
                [strongSelf tx_metalUnavailable];
                return;
            }
            id<MTLFunction> vertex = [library newFunctionWithName:@"tx_mesh_vertex"];
            id<MTLFunction> fragment = [library newFunctionWithName:@"tx_mesh_fragment"];
            if (!vertex || !fragment) {
                [strongSelf tx_metalUnavailable];
                return;
            }
            MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
            descriptor.vertexFunction = vertex;
            descriptor.fragmentFunction = fragment;
            descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            NSError *pipelineError = nil;
            id<MTLRenderPipelineState> pipeline =
                [device newRenderPipelineStateWithDescriptor:descriptor error:&pipelineError];
            if (!pipeline) {
                [strongSelf tx_metalUnavailable];
                return;
            }
            strongSelf->_pipelineState = pipeline;
            [strongSelf tx_updatePaused];
        });
    }];
}

#pragma mark - Frame

// One bloom: the hue mixed toward the black base by baseMix,
// breathing +-0.08 on its phase, clamped to 0.05-0.95 (the
// StartupBackground bloom() shape, dark mixes).
static simd_float4 TXBloomColor(double r, double g, double b,
                                double baseMix, double t, double phase) {
    double mixAmt = baseMix + sin(t + phase) * 0.08;
    if (mixAmt < 0.05) mixAmt = 0.05;
    if (mixAmt > 0.95) mixAmt = 0.95;
    double keep = 1.0 - mixAmt; // base is black, so only the hue survives
    return simd_make_float4((float)(r * keep), (float)(g * keep), (float)(b * keep), 1.0f);
}

static float TXDrift(double t, double phase, double amount) {
    return (float)(sin(t + phase) * amount);
}

- (void)tx_fillUniforms:(TXMeshUniforms *)uniforms drawableSize:(CGSize)drawableSize {
    double elapsed = _reduceMotion ? 0 : CACurrentMediaTime() - _startTime;
    double t = elapsed * (2.0 * M_PI / 10.0);
    simd_float4 base = simd_make_float4(0, 0, 0, 1);
    // deepBase: base mixed 4% toward #E6EDF3 (the theme foreground).
    simd_float4 deepBase = simd_make_float4((float)(0xE6 / 255.0 * 0.04),
                                            (float)(0xED / 255.0 * 0.04),
                                            (float)(0xF3 / 255.0 * 0.04), 1.0f);
    simd_float4 accent = TXBloomColor(0x2A / 255.0, 0xB3 / 255.0, 0xA3 / 255.0, 0.52, t, 0.0);
    simd_float4 blue = TXBloomColor(0x0A / 255.0, 0x84 / 255.0, 0xFF / 255.0, 0.62, t, 2.1);
    simd_float4 violet = TXBloomColor(0x5E / 255.0, 0x5C / 255.0, 0xE6 / 255.0, 0.58, t, 4.2);
    // Row-major, StartupBackground's colour grid.
    simd_float4 grid[16] = {
        deepBase, violet, base, blue,
        blue, accent, violet, deepBase,
        base, violet, accent, blue,
        violet, blue, deepBase, base,
    };
    memcpy(uniforms->colors, grid, sizeof(grid));
    memset(uniforms->offsets, 0, sizeof(uniforms->offsets));
    // Interior points drift on offset sines (StartupBackground
    // lines 87-92); the boundary stays anchored.
    uniforms->offsets[1 * 4 + 1] = simd_make_float2(TXDrift(t, 0.0, 0.14), TXDrift(t, 1.3, 0.12));
    uniforms->offsets[1 * 4 + 2] = simd_make_float2(TXDrift(t, 2.6, 0.13), TXDrift(t, 3.9, 0.15));
    uniforms->offsets[2 * 4 + 1] = simd_make_float2(TXDrift(t, 5.1, 0.12), TXDrift(t, 0.7, 0.14));
    uniforms->offsets[2 * 4 + 2] = simd_make_float2(TXDrift(t, 3.3, 0.15), TXDrift(t, 4.8, 0.13));
    uniforms->drawableSize = simd_make_float2((float)drawableSize.width, (float)drawableSize.height);
    uniforms->padding = simd_make_float2(0, 0);
}

- (void)drawInMTKView:(MTKView *)view {
    if (!_pipelineState || !_commandQueue) return;
    CGSize drawableSize = view.drawableSize;
    if (drawableSize.width <= 0 || drawableSize.height <= 0) return;
    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable) return;
    TXMeshUniforms uniforms;
    [self tx_fillUniforms:&uniforms drawableSize:drawableSize];
    id<MTLCommandBuffer> buffer = [_commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:_pipelineState];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [buffer presentDrawable:drawable];
    [buffer commit];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    (void)view;
    (void)size;
    if (_reduceMotion && _pipelineState) {
        [self setNeedsDisplay];
    }
}

@end
