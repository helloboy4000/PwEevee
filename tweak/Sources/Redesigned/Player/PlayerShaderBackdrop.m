// Player redesign: the animated shader backdrop drawn behind the player's UI, like chroma.pw's "Behind the
// player, a shader".
//
// A UIView backed by a CAMetalLayer, laid into the artwork field (PlayerField.x) behind the cover and the
// controls, under the lyrics backdrop and the Visualizer. Each style is one small Metal fragment shader compiled
// from source the first time it is used; a full-screen triangle is drawn every frame with a handful of
// uniforms (time, size, intensity, dim, seed), so the CPU only submits one draw call a frame and the GPU does
// the rest. The output is dimmed so white text stays readable over it. Styles: Ribbons, Prism, Caustics,
// Waterfall, Lush and Pulse; Off (the default) removes the view and its GPU work entirely.
//
// It moves only while it is in a window, Spotify is in front, Reduce Motion is off and a track is playing, at
// 30 frames a second (15 in Low Power Mode). With Reduce Motion it draws one static frame and keeps no display
// link; a paused track holds the frame; in the background or off screen the link is down and nothing is drawn.
// With "Change style with each song" on, the style and colour seed come from the playing track's URI.
//
// Threading: main thread only.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

// The vertex stage, palette and the tone/dim finish every style shares.
static NSString *const kShaderCommon =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"struct Uniforms { float width; float height; float time; float intensity; float dim; float seed; };\n"
    @"static float3 palette(float t) {\n"
    @"    return 0.5 + 0.5 * cos(6.28318 * (t + float3(0.0, 0.33, 0.67)));\n"
    @"}\n"
    @"static float3 finish(float3 c, constant Uniforms &u) {\n"
    @"    c = max(c, float3(0.0));\n"
    @"    c = 1.0 - exp(-c * (0.25 + 1.35 * u.intensity));\n"
    @"    c *= (1.0 - u.dim);\n"
    @"    return clamp(c, 0.0, 1.0);\n"
    @"}\n"
    @"vertex float4 vFullscreen(uint vid [[vertex_id]]) {\n"
    @"    float2 p = float2(float((vid << 1) & 2), float(vid & 2));\n"
    @"    return float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
    @"}\n";

// One entry per style, in SGRShaderStyle order without Off: the fragment function's name and its source.
typedef struct {
    const char *name;
    __unsafe_unretained NSString *source;
} SGRShaderStyleSource;

static SGRShaderStyleSource styleSource(NSInteger style) {
    static SGRShaderStyleSource sources[] = {
        { "fragRibbons", nil },
        { "fragPrism", nil },
        { "fragCaustics", nil },
        { "fragWaterfall", nil },
        { "fragLush", nil },
        { "fragPulse", nil },
    };
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 1: Ribbons — flowing light ribbons
        sources[0].source =
            @"fragment float4 fragRibbons(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float aspect = u.width / u.height;\n"
            @"    float2 p = float2((uv.x - 0.5) * aspect, uv.y - 0.5);\n"
            @"    float3 col = float3(0.0);\n"
            @"    for (int i = 0; i < 3; i++) {\n"
            @"        float fi = float(i);\n"
            @"        float y = 0.22 * sin(p.x * (2.8 + fi * 1.2) + u.time * (0.55 + fi * 0.22) + fi * 1.9 + u.seed * 6.0)\n"
            @"                + 0.09 * sin(p.x * 5.5 - u.time * 0.7 + fi * 2.3);\n"
            @"        float glow = exp(-abs(p.y - y) * (11.0 - fi * 2.0));\n"
            @"        col += palette(fi * 0.27 + u.time * 0.03 + u.seed) * glow * (0.8 - 0.16 * fi);\n"
            @"    }\n"
            @"    col += float3(0.02, 0.015, 0.05) * (1.0 - uv.y);\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
        // 2: Prism — glassy faceted rainbow
        sources[1].source =
            @"fragment float4 fragPrism(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float aspect = u.width / u.height;\n"
            @"    float2 p = float2((uv.x - 0.5) * aspect, uv.y - 0.5);\n"
            @"    float2 g = p * 5.0 + float2(u.time * 0.06 + u.seed * 3.0, 0.0);\n"
            @"    float2 cell = floor(g);\n"
            @"    float2 f = fract(g) - 0.5;\n"
            @"    float tri = step(abs(f.x), abs(f.y));\n"
            @"    float id = fract(sin(dot(cell + tri * 7.13, float2(12.9898, 78.233))) * 43758.5453);\n"
            @"    float angle = (id - 0.5) * 1.4 + u.time * (0.12 + 0.15 * id);\n"
            @"    float2 dir = float2(cos(angle), sin(angle));\n"
            @"    float light = 0.5 + 0.5 * dot(normalize(p + float2(0.0001)), dir);\n"
            @"    float3 rainbow = palette(length(p) * 0.7 + light * 0.55 + id * 0.45 + u.time * 0.04 + u.seed);\n"
            @"    float edge = smoothstep(0.0, 0.22, min(abs(f.x), abs(f.y)) + abs(abs(f.x) - abs(f.y)) * 0.25);\n"
            @"    float3 col = rainbow * (0.45 + 0.8 * light) * (0.55 + 0.55 * edge);\n"
            @"    float highlight = pow(max(0.0, 1.0 - length(p - dir * 0.28) * 2.2), 4.0);\n"
            @"    col += float3(0.9, 0.95, 1.0) * highlight * 0.3;\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
        // 3: Caustics — light dancing through water
        sources[2].source =
            @"fragment float4 fragCaustics(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float2 p = float2(uv.x * (u.width / u.height), uv.y) * 3.0 + u.seed * 5.0;\n"
            @"    float t = u.time * 0.35;\n"
            @"    float c = 0.0;\n"
            @"    for (int i = 0; i < 3; i++) {\n"
            @"        float fi = float(i) + 1.0;\n"
            @"        float2 q = p * fi + float2(t * (0.4 + 0.1 * fi), -t * (0.3 + 0.07 * fi));\n"
            @"        q += 0.55 * float2(sin(q.y * 1.7 + q.x * 0.6), cos(q.x * 1.5 - q.y * 0.4));\n"
            @"        c += pow(abs(sin(q.x * 2.2) * cos(q.y * 2.1)), 6.0) / fi;\n"
            @"    }\n"
            @"    c /= 1.6;\n"
            @"    float3 col = mix(float3(0.02, 0.14, 0.28), float3(0.55, 0.92, 1.0), clamp(c * 1.6, 0.0, 1.0));\n"
            @"    col += float3(0.12, 0.42, 0.65) * c * 0.7;\n"
            @"    col *= 0.55 + 0.45 * (1.0 - uv.y);\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
        // 4: Waterfall — falling light streaks and mist
        sources[3].source =
            @"fragment float4 fragWaterfall(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float x = uv.x * 16.0 + u.seed * 9.0;\n"
            @"    float colId = floor(x);\n"
            @"    float fx = fract(x) - 0.5;\n"
            @"    float rnd = fract(sin(colId * 12.9898 + u.seed * 4.1) * 43758.5453);\n"
            @"    float speed = 0.35 + 0.55 * rnd;\n"
            @"    float y = uv.y + u.time * speed;\n"
            @"    float drops = fract(y * (1.0 + rnd * 1.5) + rnd * 3.0);\n"
            @"    float streak = smoothstep(0.55, 0.95, drops) * (1.0 - smoothstep(0.95, 1.0, drops));\n"
            @"    float soft = exp(-fx * fx * 22.0);\n"
            @"    float3 col = mix(float3(0.05, 0.12, 0.32), float3(0.45, 0.8, 1.0), rnd);\n"
            @"    col = col * soft * (0.35 + 0.65 * streak) * 1.6 + float3(0.02, 0.05, 0.12) * (1.0 - uv.y);\n"
            @"    col += float3(0.10, 0.22, 0.36) * smoothstep(0.72, 1.0, uv.y) * 0.5;\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
        // 5: Lush — slow overlapping organic colour blobs
        sources[4].source =
            @"fragment float4 fragLush(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float aspect = u.width / u.height;\n"
            @"    float2 p = float2(uv.x * aspect, uv.y);\n"
            @"    float t = u.time * 0.16 + u.seed * 6.0;\n"
            @"    float3 col = float3(0.0);\n"
            @"    for (int i = 0; i < 4; i++) {\n"
            @"        float fi = float(i);\n"
            @"        float2 c = float2(0.5 * aspect + 0.45 * aspect * sin(t * (0.7 + fi * 0.23) + fi * 2.1),\n"
            @"                          0.5 + 0.38 * cos(t * (0.6 + fi * 0.31) + fi * 1.3));\n"
            @"        float2 d = (p - c) * float2(0.9, 1.4);\n"
            @"        float g = exp(-dot(d, d) * 3.2);\n"
            @"        col += palette(fi * 0.23 + 0.05 + u.seed) * g;\n"
            @"    }\n"
            @"    col *= 0.7 + 0.15 * sin(u.time * 0.4 + uv.y * 6.0);\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
        // 6: Pulse — concentric rings breathing from the centre
        sources[5].source =
            @"fragment float4 fragPulse(float4 pos [[position]], constant Uniforms &u [[buffer(0)]]) {\n"
            @"    float2 uv = pos.xy / float2(u.width, u.height);\n"
            @"    float2 p = float2((uv.x - 0.5) * (u.width / u.height), uv.y - 0.5);\n"
            @"    float r = length(p);\n"
            @"    float t = u.time;\n"
            @"    float ring = 0.0;\n"
            @"    for (int i = 0; i < 3; i++) {\n"
            @"        float fi = float(i);\n"
            @"        float wave = sin(r * (18.0 + fi * 6.0) - t * (2.2 + fi * 0.6) + fi * 1.7 + u.seed * 3.0);\n"
            @"        ring += pow(max(wave, 0.0), 10.0) * (1.0 - fi * 0.22);\n"
            @"    }\n"
            @"    float glow = exp(-r * 2.2);\n"
            @"    float3 col = palette(t * 0.04 + r * 0.35 + u.seed) * (ring * 1.5 + glow * 0.5);\n"
            @"    col += float3(0.9, 0.95, 1.0) * ring * 0.25;\n"
            @"    return float4(finish(col, u), 1.0);\n"
            @"}\n";
    });
    NSInteger index = style - 1;
    return index >= 0 && index < (NSInteger)(sizeof sources / sizeof *sources) ? sources[index] : sources[0];
}

// Must match `struct Uniforms` in the shader source.
typedef struct {
    float width, height;
    float time;
    float intensity;
    float dim;
    float seed;
} SGRShaderUniforms;

static const float kDefaultIntensity = 0.60f, kDefaultDim = 0.55f;

// A stable hash of the track's URI: the same song always gets the same style and seed.
static uint32_t fnv1a(NSString *text) {
    uint32_t hash = 2166136261u;
    const char *bytes = text.UTF8String;
    if (!bytes) return hash;
    for (const unsigned char *p = (const unsigned char *)bytes; *p; p++) {
        hash ^= *p;
        hash *= 16777619u;
    }
    return hash;
}

static SGRShaderStyle chosenStyle(void) {
    NSInteger raw = SGInt(SGRKeyPlayerShaderStyle, SGRShaderStyleOff);
    if (raw <= SGRShaderStyleOff || raw >= SGRShaderStyleOff + SGRShaderStyleCount) return SGRShaderStyleOff;
    return (SGRShaderStyle)raw;
}

SGRShaderStyle SGRPlayerShaderStyle(void) {
    return chosenStyle();
}

static SGRShaderStyle effectiveStyle(void) {
    SGRShaderStyle style = chosenStyle();
    if (style == SGRShaderStyleOff || !SGFlag(SGRKeyPlayerShaderPerTrack, NO)) return style;
    NSInteger count = SGRShaderStyleCount - 1;
    NSString *uri = SGURIString(SGPlayerState().track.URI) ?: @"";
    return (SGRShaderStyle)(1 + (NSInteger)(fnv1a(uri) % (uint32_t)count));
}

// The colour seed: the track's hash when changing with each song, else a fixed one.
static float shaderSeed(void) {
    if (!SGFlag(SGRKeyPlayerShaderPerTrack, NO)) return 0.137f;
    NSString *uri = SGURIString(SGPlayerState().track.URI) ?: @"";
    return (float)((fnv1a(uri) % 10000u) / 10000.0);
}

NSArray<NSString *> *SGRPlayerShaderStyleNames(void) {
    return @[@"Off", @"Ribbons", @"Prism", @"Caustics", @"Waterfall", @"Lush", @"Pulse"];
}

BOOL SGRPlayerShaderBackdropOn(void) {
    return chosenStyle() != SGRShaderStyleOff;
}

@interface SGRShaderBackdropView : UIView <SGPlayerStateObserver>
- (void)configureWithStyle:(SGRShaderStyle)style seed:(float)seed;
@end

@implementation SGRShaderBackdropView {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    NSMutableDictionary<NSNumber *, id> *_pipelines;   // NSNumber(style) -> MTLRenderPipelineState or NSNull
    CADisplayLink *_link;
    CFTimeInterval _clock, _lastTimestamp;
    SGRShaderStyle _style;
    float _seed;
}

+ (Class)layerClass {
    return CAMetalLayer.class;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.backgroundColor = UIColor.blackColor;
    self.opaque = YES;

    _device = MTLCreateSystemDefaultDevice();
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    layer.device = _device;
    if (_device) _queue = [_device newCommandQueue];
    _pipelines = [NSMutableDictionary dictionary];
    _seed = 0.137f;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification, UIApplicationWillResignActiveNotification,
                                      UIApplicationDidEnterBackgroundNotification, NSProcessInfoPowerStateDidChangeNotification,
                                      UIAccessibilityReduceMotionStatusDidChangeNotification]) {
        [center addObserver:self selector:@selector(updateMotionSoon) name:name object:nil];
    }
    SGAddPlayerStateObserver(self);
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_link invalidate];
}

#pragma mark - settings

- (void)configureWithStyle:(SGRShaderStyle)style seed:(float)seed {
    if (style != _style || fabsf(seed - _seed) > 0.0001f) {
        _style = style;
        _seed = seed;
        _clock = 0;
        _lastTimestamp = 0;
    }
    [self updateMotion];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    SGRShaderStyle style = effectiveStyle();
    float seed = shaderSeed();
    if (style != _style || fabsf(seed - _seed) > 0.0001f) {
        _style = style;
        _seed = seed;
        _clock = 0;
        _lastTimestamp = 0;
        if (style == SGRShaderStyleOff) {
            [self updateMotion];
            return;
        }
    }
    [self updateMotion];
}

#pragma mark - moving

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateMotion];
}

// The power state can be reported off the main thread.
- (void)updateMotionSoon {
    dispatch_async(dispatch_get_main_queue(), ^{ [self updateMotion]; });
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat scale = self.window.screen.scale ?: UIScreen.mainScreen.scale ?: 2;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    layer.contentsScale = scale;
    CGSize size = CGSizeMake(MAX(1, round(self.bounds.size.width * scale)), MAX(1, round(self.bounds.size.height * scale)));
    if (!CGSizeEqualToSize(layer.drawableSize, size)) layer.drawableSize = size;
    if (!_link) [self renderFrame];
}

- (void)updateMotion {
    BOOL active = self.window != nil && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL playing = !SGPlayerState().isPaused;
    BOOL moving = active && playing && !SGRReduceMotion() && _style != SGRShaderStyleOff && _device != nil;
    if (moving) {
        if (!_link) {
            _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
            [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
            _lastTimestamp = 0;
        }
        // One draw call a frame: 30 a second keeps the GPU and battery cost low; 15 in Low Power Mode.
        float most = NSProcessInfo.processInfo.lowPowerModeEnabled ? 15 : 30;
        _link.preferredFrameRateRange = CAFrameRateRangeMake(most / 2, most, most);
    } else {
        if (_link) {
            [_link invalidate];
            _link = nil;
        }
        // A static frame: Reduce Motion, a paused track, or the view coming back on screen.
        [self renderFrame];
    }
}

- (void)tick:(CADisplayLink *)link {
    if (_lastTimestamp > 0) _clock += MIN(link.timestamp - _lastTimestamp, 0.1);
    _lastTimestamp = link.timestamp;
    [self renderFrame];
}

#pragma mark - metal

- (id<MTLRenderPipelineState>)pipelineForStyle:(SGRShaderStyle)style {
    NSNumber *key = @(style);
    id cached = _pipelines[key];
    if (cached) return cached == NSNull.null ? nil : cached;
    if (!_device) return nil;
    SGRShaderStyleSource source = styleSource(style);
    NSString *text = [kShaderCommon stringByAppendingString:source.source ?: @""];
    MTLLanguageVersion version = MTLLanguageVersion2_0;
    if (@available(iOS 16.0, *)) version = MTLLanguageVersion3_0;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = version;
    NSError *error = nil;
    id<MTLLibrary> library = [_device newLibraryWithSource:text options:options error:&error];
    id<MTLRenderPipelineState> pipeline = nil;
    if (library) {
        id<MTLFunction> vertex = [library newFunctionWithName:@"vFullscreen"];
        id<MTLFunction> fragment = [library newFunctionWithName:[NSString stringWithUTF8String:source.name]];
        if (vertex && fragment) {
            MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = vertex;
            descriptor.fragmentFunction = fragment;
            descriptor.colorAttachments[0].pixelFormat = ((CAMetalLayer *)self.layer).pixelFormat;
            pipeline = [_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
        }
    }
    if (!pipeline) SGLog(@"shader backdrop: style %ld failed to compile: %@", (long)style, error.localizedDescription);
    _pipelines[key] = pipeline ?: NSNull.null;
    return pipeline;
}

- (void)renderFrame {
    if (!_device || _style == SGRShaderStyleOff) return;
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    if (layer.drawableSize.width < 1 || layer.drawableSize.height < 1) return;
    id<MTLRenderPipelineState> pipeline = [self pipelineForStyle:_style];
    if (!pipeline) return;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return;

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.02, 0.04, 1.0);

    SGRShaderUniforms uniforms;
    uniforms.width = (float)layer.drawableSize.width;
    uniforms.height = (float)layer.drawableSize.height;
    uniforms.time = SGRReduceMotion() ? (float)(9.0 + _seed * 11.0) : (float)_clock;
    uniforms.intensity = (float)MIN(100, MAX(0, SGInt(SGRKeyPlayerShaderIntensity, (NSInteger)lroundf(kDefaultIntensity * 100)))) / 100.0f;
    uniforms.dim = (float)MIN(90, MAX(0, SGInt(SGRKeyPlayerShaderDim, (NSInteger)lroundf(kDefaultDim * 100)))) / 100.0f;
    uniforms.seed = _seed;

    id<MTLCommandBuffer> buffer = [_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentBytes:&uniforms length:sizeof uniforms atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [buffer presentDrawable:drawable];
    [buffer commit];
}

@end

static SGRShaderBackdropView *sg_shaderView;

static UIView *overlayIn(UIView *field) {
    for (UIView *sub in field.subviews) {
        NSString *name = NSStringFromClass(sub.class);
        if ([name isEqualToString:@"SGRLyricsBackdropView"] || [name isEqualToString:@"SGRVisualiserView"]) return sub;
    }
    return nil;
}

static void placeBackdrop(UIView *view, SGRArtworkField *field) {
    UIView *overlay = overlayIn(field);
    if (view.superview != field) {
        if (overlay) [field insertSubview:view belowSubview:overlay];
        else [field addSubview:view];
    } else if (overlay) {
        NSUInteger here = [field.subviews indexOfObject:view], there = [field.subviews indexOfObject:overlay];
        if (here != NSNotFound && there != NSNotFound && here > there) [field insertSubview:view belowSubview:overlay];
    }
}

void SGRPlayerShaderBackdropUpdate(void) {
    SGRArtworkField *field = SGRPlayerField();
    SGRShaderStyle style = effectiveStyle();
    // Nothing over a Canvas clip that is still playing, as for the Lyrics backdrop and the Visualizer.
    BOOL wanted = style != SGRShaderStyleOff && field && !SGRPlayerMotionShowing();
    if (!wanted) {
        SGRShaderBackdropView *old = sg_shaderView;
        sg_shaderView = nil;
        [old removeFromSuperview];
        return;
    }
    BOOL made = !sg_shaderView;
    if (made) sg_shaderView = [[SGRShaderBackdropView alloc] initWithFrame:CGRectZero];
    placeBackdrop(sg_shaderView, field);
    CGRect frame = field.bounds;
    if (!CGRectEqualToRect(sg_shaderView.frame, frame)) sg_shaderView.frame = frame;
    [sg_shaderView configureWithStyle:style seed:shaderSeed()];
    if (made) SGLog(@"redesign player: shader backdrop on (%@)", SGRPlayerShaderStyleNames()[(NSUInteger)style]);
}
