// =====================================================================================================
// TWD2 / Telltale engine port of AURA AA v4.6 PCEF-R.  Loaded from  Android/data/<package>/files/  by libAuraAA.so.
// Changes vs the PPSSPP file: engine prelude (AURA_ENGINE block below) + every setting is wrapped in #ifndef so the
// ini (Define.NAME=VALUE) can override it.  The algorithm itself is untouched.
// =====================================================================================================
// AURA AA v4.6 PCEF-R (v4.4 base + corrected 5x5 regression fit) - PPSSPP single-pass post-shader.
//
// v4.4 NEW (my own additions, none of them is taken from FXAA / SMAA / CMAA2; all are single pass, no history):
//  * CHROMA-FAIR DISTANCE (AU_CHROMA_FAIR): the colour distance was luma weighted, so blue (weight 0.114)
//    against black / dark teal (water, blue HUD, night skies) was almost invisible to every threshold.
//    The distance is now a mix of the luma weighted distance and the largest channel difference.
//  * UNCERTAINTY PROPORTIONAL RAMP (AU_RUN_CONF): the error of a fitted edge position is ~1/run length.
//    The edge ramp width is now widened by that uncertainty: long confident runs stay crisp, 1..3 texel runs
//    (steep edges, tripod legs) get a wider ramp that hides the residual stair. Debug 6 red shows it.
//  * C1 RESOLVE (AU_RESOLVE_SMOOTH): the linear coverage ramp has a visible kink at both ends. A symmetric
//    smoothstep on the coverage removes the kink, keeps the edge position and the total ink (c(x)+c(1-x) = 1).
//  * BAND MELT + IGN DITHER (AU_BAND_MELT, AU_DITHER) - PSP specific: PSP games render in RGB565 / 5551, so skies,
//    fog and shadows have 8 / 255 wide colour steps. Where the 3x3 cross shows only a faint step (below the
//    edge threshold, so no AA runs there) a wide 5-tap blur melts the step, and interleaved gradient noise
//    (+-0.5 / 255) is added to the final colour so the 8 bit output does not re-quantise the ramp. Debug 6 green.
//  * DUAL-HYPOTHESIS RUN FUSION (AU_DUAL_RUN) - the main new method: on edges where the 3x3 field cannot tell
//    horizontal from vertical (30 / 45 / 60 degrees) the run model is evaluated for BOTH orientations and the two
//    results are fused by confidence; if they disagree the edge weight drops. v4.3 picked one orientation per
//    pixel, so neighbours could pick different ones (seams / wobble on diagonals). The second search only runs
//    in the ambiguous zone and only if it can start a run (short runs, 2..4 probes).
//  * DARK BOOST + FAINT-EDGE TOLERANCE (AU_DARK_BOOST, AU_LOWC_TOL): dark scenes (corridors, night) had edges of
//    0.03 luma that are plainly visible but fell under the absolute threshold or were split by texture noise.
//  * EDGE LOD (AU_EDGE_LOD) - PERFORMANCE: the run search reach decides the cost. It is now driven by edge contrast:
//    edges under 3x the threshold search like Quality 2, under 8x like Quality 3, strong edges keep the full
//    Quality. Faint edges have faint stairs, so the image looks the same while busy dark scenes get much cheaper.
//    Also an EXACT thin-line gate (no visual change at all): the 1-px line module is only run for an orientation
//    whose two cross neighbours differ from the centre by more than the edge threshold. Debug 7 = LOD map.
//  * MEASURED TUNING: the run model was emulated offline on synthetic straight edges (binary raster, truth = area
//    coverage of 3x3 sub-pixels). Findings: RUN_CONF and RESOLVE_SMOOTH did not reduce the error (so they default
//    to 0); trusting the run model only from span 2..4 instead of 1..2.6 lowered the mean error ~3 % (short runs
//    at 30..45 degrees are better left to the 3x3 fit). The dual fusion showed no measurable effect in the emulation.
//  * debug 6 = new stages: flat pixels green = band melt; edge pixels red = fusion zone, green = run weight,
//    blue = ramp widening.
//
// v4.2: the PS2 shader is driven by aura.ini (Sharpen, EdgeRel, EdgeAbs, ShadeTolerance, ContrastAdapt,
// ThinLine, IsolatedPixel, CornerKeep, LocalContrast, AxisSnap, TextureGuard, RunSearch, UShape, HwPair).
// PPSSPP only has 4 sliders (Strength, Quality, Debug, Sharpness), so the same ini keys are exposed as
// #define constants in the SETTINGS block below, with the same meaning and the same -1 = auto convention.
// Edit the numbers and reload the shader. Defaults reproduce the PS2 v4.1 behaviour.
//
// v4.1 vs v3.5 (what was making the result look under-smoothed):
//  * edge weight was a product of 6 attenuation factors, so even real edges ended with weight 0.6..0.8 and
//    20..40 % of the aliased pixel stayed in the output. The core weight is now boosted (saturates at 1.0
//    for confident edges); the Strength slider still scales it linearly.
//  * edge transition width: at output resolution (upscaled game) the edge ramp was one output pixel wide,
//    which makes every kink of the fitted line visible. The ramp is now at least ~0.3 source texel wide
//    (less with higher Sharpness), so reconstructed edges look smooth instead of knotted.
//  * detection thresholds lowered (low contrast edges: roofs, sky gradients, wires were skipped).
//  * thin 1-px line module (cables, antennas, fences): run-length centre line + isolation guard.
//  * Sobel weighted edge normal (better angle) and difference based horizontal / vertical choice.
//  * stronger thin line / isolated pixel handling.
//
// v4.6 PCEF-R (5x5 Coherent Edge Fit): short and medium edges used to be fitted from only the 3x3 field.
// A 5x5 two-colour field now refines the edge normal and signed offset from its first spatial moment.
// The fit is accepted only when the 5x5 samples agree with one straight edge, the 3x3 guard is clean,
// and the long-run model is not already confident. Curves, corners, textures and long runs stay on
// the existing conservative paths. This adds 16 texture reads only for selected Q3/Q4 edge pixels.
// u_setting.x = Strength   u_setting.y = Quality (1..4)
// u_setting.z = Debug: 0 off, 1 masks, 2 angle, 3 guard, 4 thin, 5 corners, 6 fusion, 7 LOD, 8 PCEF
// u_setting.w = Sharpness: 0 = most smoothing, 1 = "extra sharp" (CMAA2 idea): higher edge
//               thresholds, weaker handling of ambiguous shapes, thin-line softening off
//
// What was taken from the other techniques, and what is new:
//  FXAA 3.11   luma-style early out on a 5-tap cross, end-of-edge search with growing step,
//              thin 1-px line softening (cheap version, axis aligned lines only).
//  MLAA/SMAA   Z / U / L shape logic from the sign of the two run ends, coverage as area.
//  CMAA2       "conservative": only simple connected shapes are corrected. A ring test counts the
//              colour transitions around the pixel (clean edge = 2). Textures, grids and noise
//              have 4+ and are left alone; U shaped runs are attenuated; Sharpness = extra sharp.
//  v3 NEW      * FXAA sub-pixel idea, made conservative: an ISOLATED pixel (all 8 neighbours agree
//                with each other, only the centre differs) is pulled towards the neighbour mean.
//                Kills shimmering dots / wire ends / sparkles that edge AA cannot see.
//              * thin 1-px DIAGONAL lines are softened too (v2 only did axis aligned lines),
//                using the two-colour field, no extra fetches.
//  v3.1 NEW    * corner keeping (SMAA corner rounding idea): single-pixel corner tips, seen in the
//                ring, are blended less. Strength follows Sharpness.
//              * contrast adaptive strength: faint edges are blended less (keeps fine detail),
//                strong edges get the full correction. Strength follows Sharpness.
//              * axis snap: a fitted edge normal within ~7 degrees of horizontal / vertical is
//                snapped, so near-straight edges do not wobble.
//  v3.5 FIX    * run model was silently skipped for steep edges (~55..85 degrees: tripod legs, poles,
//                fences). Edges with runs of 2 texels give eH == eV in the 3x3 field and the tie was
//                resolved to "horizontal", where the run entry test fails. AuRunEntry() now tests
//                the preferred orientation and falls back to the other one. No extra fetches.
//                Measured (llvmpipe, plain 2-colour edge, edge position jitter in source px):
//                68 deg 0.099 -> 0.063, 75 deg 0.075 -> 0.060, 83 deg 0.070 -> 0.041; shallow
//                angles unchanged; circles / lines MSE 0.5..2 % lower at every Quality.
//  v3.4 NEW    * run model now also for SHORT runs (1..2 texels = 45..65 degree edges: tripod legs,
//                poles, fences). Before, runs under ~3 texels fell back to the crude 3x3 fit,
//                whose position is quantised to 1/9, which leaves a fine staircase.
//              * the (expensive) run search only runs on clean edges (ring transitions == 2).
//                In gravel / grass / foliage it used to start on noisy pixels and the long probes
//                made neighbouring pixels in a GPU wave wait for each other -> big fps loss.
//  v3.3        * much longer run search: shallow edges (sky / roof lines, floors) have runs of
//                20..60 texels; if neither end of the run is found the shader falls back to a
//                per-step 3x3 fit and the staircase stays. Reach per side in texels:
//                Q1 16, Q2 28, Q3 48, Q4 64 (was 8 / 12 / 22 / 32)
//  v3.2        * SMAA local contrast adaptation (3x3 version, no extra fetches): when the edges
//                of the neighbouring rows / columns are much stronger than the centre's own edge,
//                the centre only sits in the halo of a stronger edge and is blended less.
//  NEW         * the first run probe is free (read from the 3x3 field already in registers)
//              * every further probe is ONE bilinear fetch at a half-texel offset
//              * the expensive run search only runs when the 3x3 pattern says a run exists
//              * probes are spaced 1,2,3,5,8,12.. (precision only needs to be ~1/run-length)
//              * a texture guard gates every stage, debug 3 shows it
//
// Base fetches per pixel: flat 6. Edge candidate: 14. Run-search adds 2 per probe (up to Q4's 16).
// PCEF adds 16 more only on clean, uncertain Q3/Q4 edges where the run model is not confident.
//
// AURA_HW_PAIR: 1 = hardware bilinear for the pair probe (screen filter must be Linear).
// Set 0 for Nearest: each probe then costs 2 fetches.
#ifndef AURA_HW_PAIR
#define AURA_HW_PAIR 1
#endif


// ======================================= SETTINGS (same names as PS2 aura.ini) =======================================
// -1 = auto (derived from Quality / Sharpness exactly as on PS2)
#ifndef AU_SHARPEN
#define AU_SHARPEN -1.0   // contrast sharpening 0..1 (auto = Sharpness * 0.5)
#endif
#ifndef AU_EDGE_REL
#define AU_EDGE_REL -1.0   // relative edge threshold, 0.045..0.15 (lower = more edges)
#endif
#ifndef AU_EDGE_ABS
#define AU_EDGE_ABS -1.0   // absolute edge threshold, 0.023..0.075 (lower = more edges)
#endif
#ifndef AU_SHADE_TOLERANCE
#define AU_SHADE_TOLERANCE -1.0   // 0..0.45, higher = shaded areas count as one colour more readily
#endif
#ifndef AU_CONTRAST_ADAPT
#define AU_CONTRAST_ADAPT -1.0   // 0 = all edges equal .. 1 = faint edges blended less (auto = Sharpness)
#endif
#ifndef AU_THIN_LINE
#define AU_THIN_LINE 0.40  // thin 1-px line softening, 0 = off
#endif
#ifndef AU_ISOLATED_PIXEL
#define AU_ISOLATED_PIXEL 0.75  // sparkle / isolated pixel smoothing, 0 = off
#endif
#ifndef AU_CORNER_KEEP
#define AU_CORNER_KEEP 0.35  // corner tip keeping, 0 = off
#endif
#ifndef AU_LOCAL_CONTRAST
#define AU_LOCAL_CONTRAST 0.60  // local contrast adaptation 0..1, 0 = off
#endif
#ifndef AU_AXIS_SNAP
#define AU_AXIS_SNAP 0.12  // snap near horizontal / vertical edges (0.12 = ~7 degrees), 0 = off
#endif
#ifndef AU_TEXTURE_GUARD
#define AU_TEXTURE_GUARD 1.0   // 1 = leave textures / grids alone, 0 = AA everything that looks like an edge
#endif
#ifndef AU_RUN_SEARCH
#define AU_RUN_SEARCH 1.0   // 1 = long edge run model (best for shallow edges), 0 = off (faster)
#endif
#ifndef AU_USHAPE
#define AU_USHAPE 0.60  // weight of U shaped runs, 1 = no attenuation
#endif
#ifndef AU_THIN_MODULE
#define AU_THIN_MODULE 1.0   // 1 = run-length 1-px line module (cables, antennas, fences), 0 = off
#endif
// PSP only (not in the PS2 shader, the output is upscaled here):
#ifndef AU_EDGE_SOFT
#define AU_EDGE_SOFT 1.0   // minimum edge ramp width scale, 0 = one output pixel (crisp)
#endif
#ifndef AU_CORE_BOOST
#define AU_CORE_BOOST 1.4   // boosts confident edge weights to full strength, 1 = off
#endif
// v4.4 (new, PSP only; retained in v4.5):
#ifndef AU_CHROMA_FAIR
#define AU_CHROMA_FAIR 0.20  // 0 = luma weighted distance (v4.3), 1 = max channel difference (blue / red edges count fully)
#endif
#ifndef AU_RUN_CONF
#define AU_RUN_CONF 0.00  // ramp widening for short, uncertain runs, 0 = off (measured: no gain on straight edges)
#endif
#ifndef AU_RESOLVE_SMOOTH
#define AU_RESOLVE_SMOOTH 0.00  // C1 smoothing of the coverage ramp ends, 0 = linear ramp (measured: no gain)
#endif
#ifndef AU_BAND_MELT
#define AU_BAND_MELT 0.60  // melts 565 / 5551 colour bands in faint gradients, 0 = off
#endif
#ifndef AU_DITHER
#define AU_DITHER 1.0   // output dither amplitude in 1/255 steps, 0 = off
#endif
#ifndef AU_DARK_BOOST
#define AU_DARK_BOOST 1.0   // dark scenes: lowers the absolute edge threshold where it is dark (eye sees dark steps), 0 = off
#endif
#ifndef AU_LOWC_TOL
#define AU_LOWC_TOL 0.12  // extra shade tolerance on faint edges so texture noise does not break the edge, 0 = off
#endif
#ifndef AU_EDGE_LOD
#define AU_EDGE_LOD 1.0   // contrast driven search budget: faint edges use a shorter run search (faster), 0 = always full Quality
#endif
#ifndef AU_RUN_TRUST_LO
#define AU_RUN_TRUST_LO 2.0    // run span (texels) where the run model starts to be trusted over the 3x3 fit (v4.3: 1.0)
#endif
#ifndef AU_RUN_TRUST_HI
#define AU_RUN_TRUST_HI 4.0    // run span where it is fully trusted (v4.3: 2.6)
#endif
#ifndef AU_DUAL_RUN
#define AU_DUAL_RUN 1.0   // dual-hypothesis run fusion on ambiguous (30..60 degree) edges, 0 = single orientation (v4.3)
#endif
#ifndef AU_PCEF
#define AU_PCEF 1.0   // v4.6 corrected 5x5 regression reconstruction, 0 = off
#endif
#ifndef AU_PCEF_STRENGTH
#define AU_PCEF_STRENGTH 0.98  // maximum blend from the 3x3 fit to the coherent 5x5 fit
#endif
// =====================================================================================================================

#ifdef GL_ES
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
precision mediump int;
#endif

#ifdef AURA_ENGINE
// ---- Telltale engine build: the hook injects these defines and sets the uniforms ----------------------------------
// AURA_SAMPLER_NAME = name of the sampler the engine FXAA pass already binds (parsed from the original shader)
uniform sampler2D AURA_SAMPLER_NAME;
#define AURA_TEX AURA_SAMPLER_NAME
uniform vec2 u_texelDelta;   // 1 / source texture size
uniform vec2 u_pixelDelta;   // 1 / output viewport size
uniform vec4 u_setting;      // Strength, Quality, Debug, Sharpness
uniform vec4 u_aura_vp;      // viewport x, y, 1/width, 1/height
// no varying from the engine vertex shader is needed: UV is rebuilt from gl_FragCoord
#ifdef AURA_FLIPY
#define v_texcoord0 vec2((gl_FragCoord.x - u_aura_vp.x) * u_aura_vp.z, 1.0 - (gl_FragCoord.y - u_aura_vp.y) * u_aura_vp.w)
#else
#define v_texcoord0 vec2((gl_FragCoord.x - u_aura_vp.x) * u_aura_vp.z, (gl_FragCoord.y - u_aura_vp.y) * u_aura_vp.w)
#endif
#else
// ---- original PPSSPP layout (kept so the same file still works there) ---------------------------------------------
uniform sampler2D sampler0;
#define AURA_TEX sampler0
uniform vec2 u_texelDelta;
uniform vec2 u_pixelDelta;
uniform vec4 u_setting;
varying vec2 v_texcoord0;
#endif

const vec3 AU_W = vec3(0.299, 0.587, 0.114);
float AuLuma(vec3 c) { return dot(c, AU_W); }
vec3 AuFetch(vec2 p) { return texture2D(AURA_TEX, p).rgb; }
float AuDist(vec3 a, vec3 b)
{
    vec3 d = abs(a - b);
    return mix(dot(d, AU_W), max(d.r, max(d.g, d.b)), AU_CHROMA_FAIR);
}
// interleaved gradient noise, -0.5 .. 0.5, per output pixel
float AuDither() { return fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) - 0.5; }
vec3 AuOut(vec3 c) { return clamp(c + AuDither() * (AU_DITHER / 255.0), 0.0, 1.0); }
vec3 AuSq(vec3 c) { return c * c; }
vec3 AuSqrt(vec3 c) { return sqrt(max(c, vec3(0.0))); }

// distance (texels) of run probe number i (2..12) for the chosen quality; 0 = unused.
// probe 1 is free (comes from the 3x3 field). Tables:
//  Q1: 1 2 4 8 16   Q2: 1 2 3 5 8 12 18 28   Q3: 1 2 3 4 6 9 14 22 32 48   Q4: 1 2 3 4 6 8 11 16 24 32 48 64
float AuPos(float qual, float i)
{
    if (qual < 1.5) return i < 2.5 ? 2.0 : (i < 3.5 ? 4.0 : (i < 4.5 ? 8.0 : (i < 5.5 ? 16.0 : 0.0)));
    if (qual < 2.5) return i < 3.5 ? i : (i < 4.5 ? 5.0 : (i < 5.5 ? 8.0 : (i < 6.5 ? 12.0 : (i < 7.5 ? 18.0 : (i < 8.5 ? 28.0 : 0.0)))));
    if (qual < 3.5) return i < 4.5 ? i : (i < 5.5 ? 6.0 : (i < 6.5 ? 9.0 : (i < 7.5 ? 14.0 : (i < 8.5 ? 22.0 : (i < 9.5 ? 32.0 : (i < 10.5 ? 48.0 : 0.0))))));
    return i < 4.5 ? i : (i < 5.5 ? 6.0 : (i < 6.5 ? 8.0 : (i < 7.5 ? 11.0 : (i < 8.5 ? 16.0 : (i < 9.5 ? 24.0 : (i < 10.5 ? 32.0 : (i < 11.5 ? 48.0 : (i < 12.5 ? 64.0 : 0.0))))))));
}

// area of a pixel footprint (half sizes hx, hy) behind a straight edge; t = signed distance
// of the pixel centre to the edge along the normal (positive = behind it)
float AuBoxCov(float t, float hx, float hy)
{
    float a = max(max(hx, hy), 0.001);
    float b = max(min(hx, hy), 0.001);
    float r = clamp(a + b - abs(t), 0.0, 2.0 * b);
    float tail = r * r / (8.0 * a * b);
    return abs(t) <= a - b ? 0.5 + t / (2.0 * a) : (t > 0.0 ? 1.0 - tail : tail);
}

// PCEF residual: how closely one fitted half-plane reproduces a sample in the 5x5 field.
float AuPcefErr(float f, float x, float y, vec2 n, float d)
{
    return abs(f - step(0.0, dot(n, vec2(x, y)) - d));
}

vec3 AuSharpen(vec3 c, vec3 n, vec3 s, vec3 w, vec3 e, float amount)
{
    if (amount <= 0.001) return c;
    vec3 mn = min(c, min(min(n, s), min(w, e)));
    vec3 mx = max(c, max(max(n, s), max(w, e)));
    vec3 avg = (n + s + w + e) * 0.25;
    vec3 amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, vec3(0.0001)), 0.0, 1.0));
    return clamp(c + (c - avg) * (amount * 2.0) * amp, mn, mx);
}

// ~0 while the pair (row texel, texel across the edge) is still the original configuration;
// > +0.25 when the run ended towards the other colour, < -0.25 when it ended towards ours
float AuProbe(vec2 q, vec2 across, vec3 center, vec3 axis, float invAxis2)
{
#if AURA_HW_PAIR
    vec3 c = AuFetch(q + across * 0.5);
#else
    vec3 c = (AuFetch(q) + AuFetch(q + across)) * 0.5;
#endif
    return dot(c - center, axis) * invAxis2 - 0.5;
}

// two-colour field of one neighbour: 0 = centre colour, 1 = the other colour
#define AUF(CC) clamp((clamp(dot((CC) - center, axisG) * invG, 0.0, 1.0) - dz) * dzS, 0.0, 1.0)


// can a run search start here for the given orientation? (a row neighbour has our colour while
// its neighbour across the edge has the other colour: the edge continues along that side)
bool AuRunEntry(bool horz, float fN, float fS, float fW, float fE, float fNW, float fNE, float fSW, float fSE)
{
    bool pickA = horz ? (fN >= fS) : (fW >= fE);
    float rowM = horz ? fW : fN;
    float rowP = horz ? fE : fS;
    float acM = horz ? (pickA ? fNW : fSW) : (pickA ? fNW : fNE);
    float acP = horz ? (pickA ? fNE : fSE) : (pickA ? fSW : fSE);
    return (rowM < 0.5 && acM > 0.5) || (rowP < 0.5 && acP > 0.5);
}

// ---- thin 1-px lines (v4.3: sub-texel + long runs) ------------------------------------------------
// score 0..1: L is a one-texel-wide line over a uniform background (P1, P2 = texels on both sides)
float AuLineScore(vec3 L, vec3 P1, vec3 P2, float edgeT)
{
    float cm = min(AuDist(L, P1), AuDist(L, P2));
    float mis = AuDist(P1, P2);
    return smoothstep(edgeT, edgeT * 2.0, cm) * (1.0 - smoothstep(0.25, 0.5, mis / max(cm, 0.0001)));
}

// share (0..1) of the output pixel footprint [p - wp/2, p + wp/2] covered by the band [c - hh, c + hh]
// (all in source texels, perpendicular to the line, relative to the centre of the current texel)
float AuBandPix(float c, float hh, float p, float wp)
{
    float lo = max(c - hh, p - 0.5 * wp);
    float hi = min(c + hh, p + 0.5 * wp);
    return clamp((hi - lo) / wp, 0.0, 1.0);
}

// Re-draws a 1-px line (running along 'tang') as an anti-aliased band whose centre line follows the run
// structure: the line crosses half a row at every run end, so inside a run of length Lr the centre moves
// 1/Lr rows per texel. v4.3: the band is evaluated for the OUTPUT pixel (subv = position inside the source
// texel, wp = output pixel footprint in texels), so on an upscaled screen the line is a smooth slanted band
// instead of a stair of texel blocks. Runs are searched up to maxPos texels (wires have runs of 30..60).
// Returns vec4(colour, weight).
vec4 AuThinLine(vec2 uv, vec2 tx, bool horz, vec3 center, vec3 pA, vec3 pB, float edgeT, float scoreMul,
                vec2 subv, float wp, float maxPos)
{
    vec2 perp = horz ? vec2(0.0, tx.y) : vec2(tx.x, 0.0);
    vec2 tang = horz ? vec2(tx.x, 0.0) : vec2(0.0, tx.y);
    vec3 pAA = AuFetch(uv - perp * 2.0);
    vec3 pBB = AuFetch(uv + perp * 2.0);
    float s0 = AuLineScore(center, pA, pB, edgeT);
    float sA = AuLineScore(pA, pAA, center, edgeT);
    float sB = AuLineScore(pB, center, pBB, edgeT);
    float k = 0.0; float score = s0; vec3 L = center; vec3 bg = (pA + pB) * 0.5;
    if (sA > score) { k = -1.0; score = sA; L = pA; bg = (pAA + center) * 0.5; }
    if (sB > score) { k =  1.0; score = sB; L = pB; bg = (center + pBB) * 0.5; }
    if (score < 0.01) return vec4(center, 0.0);
    // isolation: the texels beyond the line's background should be background too, otherwise this is a fine
    // periodic pattern (hatching, scanlines, fences) that the regular filter damps instead
    float farM = (k == 0.0) ? max(AuDist(pAA, pA), AuDist(pBB, pB)) : ((k < 0.0) ? AuDist(pBB, center) : AuDist(pAA, center));
    score *= 1.0 - smoothstep(0.30, 0.70, farM / max(AuDist(L, bg), 0.0001));
    if (score < 0.01) return vec4(center, 0.0);
    float thr = 0.5 * AuDist(L, bg);
    vec2 row = perp * k;
    float nLast = 0.0, pLast = 0.0, prevN = 0.0, prevP = 0.0;
    float dirN = 0.0, dirP = 0.0, thick = 0.0;
    bool doneN = false, doneP = false, foundN = false, foundP = false;
    for (int i = 1; i <= 12; ++i)
    {
        float pos = i <= 4 ? float(i) : (i == 5 ? 6.0 : (i == 6 ? 8.0 : (i == 7 ? 11.0 : (i == 8 ? 16.0 : (i == 9 ? 24.0 : (i == 10 ? 32.0 : (i == 11 ? 48.0 : 64.0)))))));
        if ((doneN && doneP) || pos > maxPos) break;
        if (!doneN)
        {
            if (AuDist(AuFetch(uv - tang * pos + row), L) < thr)
            {
                prevN = pos;
                if (pos < 2.5 && min(AuDist(AuFetch(uv - tang * pos + row - perp), L), AuDist(AuFetch(uv - tang * pos + row + perp), L)) < thr) thick = 1.0;
            }
            else
            {
                doneN = true; foundN = true;
                nLast = (prevN + pos - 1.0) * 0.5;
                float up = AuDist(AuFetch(uv - tang * pos + row - perp), L) < thr ? 1.0 : 0.0;
                float dn = AuDist(AuFetch(uv - tang * pos + row + perp), L) < thr ? 1.0 : 0.0;
                dirN = dn - up;
            }
        }
        if (!doneP)
        {
            if (AuDist(AuFetch(uv + tang * pos + row), L) < thr)
            {
                prevP = pos;
                if (pos < 2.5 && min(AuDist(AuFetch(uv + tang * pos + row - perp), L), AuDist(AuFetch(uv + tang * pos + row + perp), L)) < thr) thick = 1.0;
            }
            else
            {
                doneP = true; foundP = true;
                pLast = (prevP + pos - 1.0) * 0.5;
                float up = AuDist(AuFetch(uv + tang * pos + row - perp), L) < thr ? 1.0 : 0.0;
                float dn = AuDist(AuFetch(uv + tang * pos + row + perp), L) < thr ? 1.0 : 0.0;
                dirP = dn - up;
            }
        }
    }
    if (!foundN) nLast = prevN;
    if (!foundP) pLast = prevP;
    float Lr = nLast + pLast + 1.0;
    // slope in rows per texel along +tang
    float slope = 0.0;
    if (foundN && foundP) { if (dirN * dirP < -0.5) slope = dirP / Lr; }
    else if (foundP) slope = dirP / Lr;
    else if (foundN) slope = -dirN / Lr;
    float u = (nLast - pLast) * 0.5;
    float hh = 0.5 * sqrt(1.0 + slope * slope);
    // position uncertainty: a flat run with no visible end can sit anywhere within +-0.5 row, so spread the band
    float unc = (foundN && foundP) ? ((abs(slope) > 0.0) ? 0.0 : 0.5) : ((foundN || foundP) ? 0.5 : 1.0);
    float sp = 0.41 * unc;
    // sub-texel position of this output pixel: tau along the line, p across it
    float tau = horz ? subv.x : subv.y;
    float p   = horz ? subv.y : subv.x;
    float yc = k + slope * (u + tau);
    float hw = 0.5 * wp * abs(slope);
    float cov = 0.0;
    for (int j = -1; j <= 1; ++j)
    {
        float yo = yc + float(j) * sp;
        float cj = 0.25 * AuBandPix(yo - hw, hh, p, wp) + 0.5 * AuBandPix(yo, hh, p, wp) + 0.25 * AuBandPix(yo + hw, hh, p, wp);
        cov += cj * (j == 0 ? 0.5 : 0.25);
    }
    vec3 base = (k == 0.0) ? bg : center;
    float runOk = (1.0 - thick) * smoothstep(1.0, 2.5, Lr);
    return vec4(AuSqrt(mix(AuSq(base), AuSq(L), cov)), score * scoreMul * runOk);
}

// ---- v4.4 NEW: run model of ONE orientation, as a function (so two orientations can be fused) --------
// returns vec2(coverage, weight); weight 0 = no run can start here for this orientation
vec2 AuRunModel(bool horz, vec2 uv, vec2 tx, vec2 subv, float wPix, float quality, vec3 center,
                vec3 n, vec3 s, vec3 w, vec3 e, vec4 fa, vec4 fb, out vec3 cAcross, out float runUnc)
{
    float fN = fa.x, fS = fa.y, fW = fa.z, fE = fa.w;
    float fNW = fb.x, fNE = fb.y, fSW = fb.z, fSE = fb.w;
    cAcross = center;
    runUnc = 0.0;
    bool pickA = horz ? (fN >= fS) : (fW >= fE);
    float rowM = horz ? fW : fN;
    float rowP = horz ? fE : fS;
    float acM = horz ? (pickA ? fNW : fSW) : (pickA ? fNW : fNE);
    float acP = horz ? (pickA ? fNE : fSE) : (pickA ? fSW : fSE);
    if (!((rowM < 0.5 && acM > 0.5) || (rowP < 0.5 && acP > 0.5))) return vec2(0.0);
    cAcross = horz ? (pickA ? n : s) : (pickA ? w : e);
    vec2 perp = horz ? vec2(0.0, tx.y) : vec2(tx.x, 0.0);
    vec2 tang = horz ? vec2(tx.x, 0.0) : vec2(0.0, tx.y);
    vec2 across = pickA ? -perp : perp;
    vec3 axis = cAcross - center;
    float invAxis2 = 1.0 / max(dot(axis, axis), 0.0001);
    // probe 1 is free: read from the 3x3 field
    float endN = (rowM + acM) * 0.5 - 0.5;
    float endP = (rowP + acP) * 0.5 - 0.5;
    bool doneN = abs(endN) >= 0.25;
    bool doneP = abs(endP) >= 0.25;
    float distN = 1.0, distP = 1.0, prevN = 1.0, prevP = 1.0;
    for (int i = 2; i <= 12; ++i)
    {
        float pos = AuPos(quality, float(i));
        if (pos < 0.5 || (doneN && doneP)) break;
        float sN = 0.0, sP = 0.0;
        // the first two probes are fetched on both sides without waiting (parallel)
        if (!doneN || pos < 3.5) sN = AuProbe(uv - tang * pos, across, center, axis, invAxis2);
        if (!doneP || pos < 3.5) sP = AuProbe(uv + tang * pos, across, center, axis, invAxis2);
        if (!doneN)
        {
            if (abs(sN) >= 0.25) { doneN = true; endN = sN; distN = pos - (pos - prevN - 1.0) * 0.5; }
            else { prevN = pos; distN = pos; }
        }
        if (!doneP)
        {
            if (abs(sP) >= 0.25) { doneP = true; endP = sP; distP = pos - (pos - prevP - 1.0) * 0.5; }
            else { prevP = pos; distP = pos; }
        }
    }
    float span = distN + distP;
    float runL = max(span - 1.0, 1.0);
    float tau = horz ? subv.x : subv.y;
    float tN = distN - 0.5 + tau;
    float tP = distP - 0.5 - tau;
    float offN = (endN >= 0.0) ? max(0.5 - tN / runL, 0.0) : 0.0;
    float offP = (endP >= 0.0) ? max(0.5 - tP / runL, 0.0) : 0.0;
    float runOff = (span > 1.5) ? min(max(offN, offP), 0.5) : 0.0;
    float wRun = (doneN || doneP) ? smoothstep(AU_RUN_TRUST_LO, AU_RUN_TRUST_HI, span) : 0.0;
    // U shape (both ends bend the same way): a notch, not a straight edge -> attenuate
    if (doneN && doneP && ((endN >= 0.0) == (endP >= 0.0))) wRun *= AU_USHAPE;
    float sAcross = (horz ? subv.y : subv.x) * (pickA ? -1.0 : 1.0);
    // v4.4: the fitted position is uncertain by ~1/runL, so short runs get a wider ramp
    runUnc = AU_RUN_CONF * 1.5 / runL;
    float wRunPix = wPix * (1.0 + runUnc);
    float covRun = clamp((sAcross - (0.5 - runOff)) / wRunPix + 0.5, 0.0, 1.0) * smoothstep(0.0, 0.05, runOff);
    return vec2(covRun, wRun);
}

void main()
{
    vec2 tx = u_texelDelta;
    vec2 px = (u_pixelDelta.x > 0.0 && u_pixelDelta.y > 0.0) ? u_pixelDelta : u_texelDelta;
    vec2 g = v_texcoord0 / tx;
    vec2 cell = floor(g);
    vec2 subv = g - cell - 0.5;
    vec2 uv = (cell + 0.5) * tx;
    float strength = u_setting.x;
    float quality = u_setting.y;
    float cons = clamp(u_setting.w, 0.0, 1.0);
    bool debugMode = u_setting.z > 0.5;
    if (u_setting.y < 0.5) { strength = 0.8; quality = 2.0; cons = 0.5; debugMode = false; }
    float sharpAmt = AU_SHARPEN < 0.0 ? cons * 0.5 : clamp(AU_SHARPEN, 0.0, 1.0);

    vec3 center = AuFetch(uv);
    vec3 smoothC = AuFetch(v_texcoord0);
    if (strength <= 0.001) { gl_FragColor = vec4(debugMode ? vec3(1.0, 0.0, 1.0) : smoothC, 1.0); return; }

    // ---- 1. cross + early out ----------------------------------------------------------
    vec3 n = AuFetch(uv - vec2(0.0, tx.y));
    vec3 s = AuFetch(uv + vec2(0.0, tx.y));
    vec3 w = AuFetch(uv - vec2(tx.x, 0.0));
    vec3 e = AuFetch(uv + vec2(tx.x, 0.0));
    vec3 sharpC = AuSharpen(center, n, s, w, e, sharpAmt);
    float dN = AuDist(n, center), dS = AuDist(s, center), dW = AuDist(w, center), dE = AuDist(e, center);
    float lMax = max(AuLuma(center), max(max(AuLuma(n), AuLuma(s)), max(AuLuma(w), AuLuma(e))));
    float range = max(max(max(dN, dS), max(dW, dE)), max(AuDist(n, s), AuDist(w, e)));

    float relT, absT;
    if (quality >= 3.5)      { relT = 0.045; absT = 0.0230; }
    else if (quality >= 2.5) { relT = 0.075; absT = 0.0350; }
    else if (quality >= 1.5) { relT = 0.105; absT = 0.0500; }
    else                     { relT = 0.150; absT = 0.0750; }
    if (AU_EDGE_REL >= 0.0) relT = AU_EDGE_REL;
    if (AU_EDGE_ABS >= 0.0) absT = AU_EDGE_ABS;
    float gain = clamp(strength * 1.6 + 0.1, 0.0, 1.0);
    if (strength < 0.05) gain = strength * 20.0 * gain;
    // shading tolerance: a texel within dz of a colour counts as that colour (skin, cloth)
    float dz = quality >= 3.5 ? 0.20 : (quality >= 2.5 ? 0.17 : (quality >= 1.5 ? 0.14 : 0.08));
    if (AU_SHADE_TOLERANCE >= 0.0) dz = clamp(AU_SHADE_TOLERANCE, 0.0, 0.45);
    float dzS = 1.0 / (1.0 - 2.0 * dz);
    // v4.4 dark boost: a step of 0.03 in a dark corridor is clearly visible but sat below the absolute threshold
    absT *= mix(1.0, 0.35 + 0.65 * smoothstep(0.0, 0.35, lMax), AU_DARK_BOOST);
    float edgeT = max(absT, lMax * relT) * (1.0 + 0.35 * cons);
    if (range < edgeT)
    {
        // v4.4 band melt: a faint step (565 / 5551 colour band) is below the edge threshold, melt it with a wide blur
        vec3 flatC = smoothC;
        float melt = 0.0;
        if (AU_BAND_MELT > 0.0 && range > 0.002)
        {
            float lim = min(edgeT, 0.06);
            melt = (1.0 - smoothstep(lim * 0.5, lim, range)) * AU_BAND_MELT;
            if (melt > 0.001)
            {
                vec2 h = 1.5 * tx;
                vec3 wide = (AuFetch(uv + vec2(h.x, 0.0)) + AuFetch(uv - vec2(h.x, 0.0))
                           + AuFetch(uv + vec2(0.0, h.y)) + AuFetch(uv - vec2(0.0, h.y))) * 0.25;
                vec3 blur = center * 0.25 + (n + s + w + e) * 0.0625 + wide * 0.5;
                flatC = mix(smoothC, blur, melt);
            }
        }
        if (debugMode) { gl_FragColor = vec4(0.0, (u_setting.z > 5.5 && u_setting.z < 6.5) ? melt : 0.0, 0.0, 1.0); return; }
        gl_FragColor = vec4(AuOut(flatC + (sharpC - center) * (1.0 - melt)), 1.0);
        return;
    }
    // v4.4: faint edge over a noisy texture: widen the shade tolerance, otherwise the noise splits the
    // two-colour field, the texture guard sees 4+ transitions and the edge is left un-smoothed
    dz = min(dz + AU_LOWC_TOL * (1.0 - smoothstep(edgeT * 1.5, edgeT * 5.0, range)), 0.40);
    dzS = 1.0 / (1.0 - 2.0 * dz);
    // v4.4 EDGE LOD: the run search reach is the main cost. A faint edge (< 3x threshold) has barely visible stairs,
    // so it gets the Q2 reach (28 texels); medium edges (< 8x) get at most Q3 (48). Strong edges keep full Quality.
    float qEff = quality;
    if (AU_EDGE_LOD > 0.5) qEff = range < edgeT * 3.0 ? min(quality, 2.0) : (range < edgeT * 8.0 ? min(quality, 3.0) : quality);
    float fade = smoothstep(edgeT, edgeT * 1.4, range);
    // contrast adaptive strength: 1.0 at strong edges, down to 0.5 at faint ones (scaled by cons)
    float cAdapt = AU_CONTRAST_ADAPT < 0.0 ? cons : clamp(AU_CONTRAST_ADAPT, 0.0, 1.0);
    float cGain = mix(1.0, 0.7 + 0.3 * smoothstep(edgeT * 1.4, edgeT * 4.0, range), cAdapt);

    // ---- thin 1-px axis aligned line (FXAA subpixel idea, no extra fetches) -------------
    float thin = 0.0;
    vec3 thinBg = center;
    {
        float hm = min(dN, dS), vm = min(dW, dE);
        if (hm > edgeT && AuDist(n, s) < 0.4 * hm && max(dW, dE) < 0.4 * hm) { thin = 1.0; thinBg = (n + s) * 0.5; }
        else if (vm > edgeT && AuDist(w, e) < 0.4 * vm && max(dN, dS) < 0.4 * vm) { thin = 1.0; thinBg = (w + e) * 0.5; }
    }

    // ---- 2. diagonals + two-colour field ------------------------------------------------
    vec3 nw = AuFetch(uv + vec2(-tx.x, -tx.y));
    vec3 ne = AuFetch(uv + vec2( tx.x, -tx.y));
    vec3 sw = AuFetch(uv + vec2(-tx.x,  tx.y));
    vec3 se = AuFetch(uv + vec2( tx.x,  tx.y));
    vec3 cOther = n; float dBest = dN;
    if (dS > dBest) { cOther = s; dBest = dS; }
    if (dW > dBest) { cOther = w; dBest = dW; }
    if (dE > dBest) { cOther = e; dBest = dE; }
    float dd;
    dd = AuDist(nw, center); if (dd > dBest) { cOther = nw; dBest = dd; }
    dd = AuDist(ne, center); if (dd > dBest) { cOther = ne; dBest = dd; }
    dd = AuDist(sw, center); if (dd > dBest) { cOther = sw; dBest = dd; }
    dd = AuDist(se, center); if (dd > dBest) { cOther = se; dBest = dd; }
    vec3 axisG = cOther - center;
    float invG = 1.0 / max(dot(axisG, axisG), 0.0001);
    float fN = AUF(n), fS = AUF(s), fW = AUF(w), fE = AUF(e);
    float fNW = AUF(nw), fNE = AUF(ne), fSW = AUF(sw), fSE = AUF(se);

    // ---- texture guard (CMAA2: conservative) -------------------------------------------
    // transitions of the binary ring around the pixel: clean edge / corner = 2, thin line = 4,
    // texture / noise / grid = 4..8
    float bN = step(0.5, fN), bNE = step(0.5, fNE), bE = step(0.5, fE), bSE = step(0.5, fSE);
    float bS = step(0.5, fS), bSW = step(0.5, fSW), bW = step(0.5, fW), bNW = step(0.5, fNW);
    float T = abs(bN - bNE) + abs(bNE - bE) + abs(bE - bSE) + abs(bSE - bS)
            + abs(bS - bSW) + abs(bSW - bW) + abs(bW - bNW) + abs(bNW - bN);
    // corner keeping: a single "other" texel (or a single own texel) in the ring is a corner tip
    float nOther = bN + bNE + bE + bSE + bS + bSW + bW + bNW;
    float cornerKeep = (T < 2.5 && (nOther < 1.5 || nOther > 6.5)) ? 1.0 : 0.0;
    // local contrast adaptation: strongest edge between neighbours vs the centre's own edge
    float lcaNb = max(max(max(AuDist(nw, n), AuDist(n, ne)), max(AuDist(sw, s), AuDist(s, se))),
                      max(max(AuDist(nw, w), AuDist(w, sw)), max(AuDist(ne, e), AuDist(e, se))));
    float lcaDom = max(max(dN, dS), max(dW, dE));
    float lca = mix(1.0, smoothstep(0.2, 0.6, lcaDom / max(lcaNb, 0.0001)), AU_LOCAL_CONTRAST);
    float gT = mix(1.0, T < 2.5 ? 1.0 : (T < 4.5 ? mix(0.65, 0.25, cons) : 0.0), clamp(AU_TEXTURE_GUARD, 0.0, 1.0));
    float mixAmt = fN * (1.0 - fN) + fS * (1.0 - fS) + fW * (1.0 - fW) + fE * (1.0 - fE)
                 + fNW * (1.0 - fNW) + fNE * (1.0 - fNE) + fSW * (1.0 - fSW) + fSE * (1.0 - fSE);
    float clean = smoothstep(0.55, 0.9, 1.0 - 0.5 * mixAmt);
    float guardW = gT * clean;

    // ---- 3. short edges: flat 3x3 moment fit --------------------------------------------
    float a = (fN + fS + fW + fE + fNW + fNE + fSW + fSE) * (1.0 / 9.0);
    vec2 S = vec2((2.0 * fE + fNE + fSE) - (2.0 * fW + fNW + fSW), (2.0 * fS + fSW + fSE) - (2.0 * fN + fNW + fNE)) * (1.0 / 12.0);
    float sl = length(S);
    vec2 nrm = S / max(sl, 0.0001);
    // axis snap (within ~7 degrees)
    if (abs(nrm.y) < AU_AXIS_SNAP) nrm = vec2(nrm.x < 0.0 ? -1.0 : 1.0, 0.0);
    else if (abs(nrm.x) < AU_AXIS_SNAP) nrm = vec2(0.0, nrm.y < 0.0 ? -1.0 : 1.0);
    float d = max(2.6 * (0.5 - a), 0.0);
    vec2 foot = clamp(px / tx, vec2(0.1), vec2(1.0));
    // v4.1: minimum edge transition width (source texels), smaller with higher Sharpness
    foot = max(foot, vec2(AU_EDGE_SOFT * (0.18 + 0.25 * (1.0 - cons))));
    float wPix = 0.5 * (foot.x + foot.y);
    // the other colour lies on the +nrm side of the edge
    float cov3 = AuBoxCov(-(d - dot(nrm, subv)), 0.5 * foot.x * abs(nrm.x), 0.5 * foot.y * abs(nrm.y));
    float fitGate = smoothstep(0.05, 0.15, sl);
    float wB = fN * fN + fS * fS + fW * fW + fE * fE + fNW * fNW + fNE * fNE + fSW * fSW + fSE * fSE;
    vec3 cB = wB > 0.001 ? (n * (fN * fN) + s * (fS * fS) + w * (fW * fW) + e * (fE * fE)
                          + nw * (fNW * fNW) + ne * (fNE * fNE) + sw * (fSW * fSW) + se * (fSE * fSE)) / wB
                         : cOther;

    // ---- 3b. thin diagonal lines + isolated pixels (no extra fetches) -----------------------
    // diagonal 1-px line of the centre colour: both diagonal neighbours on one diagonal are
    // the centre colour, the other six texels are the other colour
    if (thin < 0.5)
    {
        bool ring6 = fN > 0.5 && fE > 0.5 && fS > 0.5 && fW > 0.5;
        bool dg1 = ring6 && fNW < 0.5 && fSE < 0.5 && fNE > 0.5 && fSW > 0.5;
        bool dg2 = ring6 && fNE < 0.5 && fSW < 0.5 && fNW > 0.5 && fSE > 0.5;
        if (dg1 || dg2) { thin = 1.0; thinBg = cB; }
    }
    float thinAmt = thin * fade * gain * AU_THIN_LINE * (1.0 - 0.6 * cons);
    vec3 thinC = AuSqrt(mix(AuSq(center), AuSq(thinBg), AU_THIN_LINE * (1.0 - 0.6 * cons)));

    // isolated pixel (FXAA sub-pixel idea): neighbours agree with each other, centre does not
    vec3 nbAvg = (n + s + w + e + nw + ne + sw + se) * 0.125;
    float nbDev = AuDist(center, nbAvg);
    float nbSpread = max(max(max(AuDist(n, nbAvg), AuDist(s, nbAvg)), max(AuDist(w, nbAvg), AuDist(e, nbAvg))),
                         max(max(AuDist(nw, nbAvg), AuDist(ne, nbAvg)), max(AuDist(sw, nbAvg), AuDist(se, nbAvg))));
    float iso = (1.0 - smoothstep(0.25, 0.6, nbSpread / max(nbDev, 0.0001))) * smoothstep(edgeT, edgeT * 2.0, nbDev);
    float isoAmt = iso * gain * AU_ISOLATED_PIXEL * (1.0 - 0.5 * cons);
    vec3 isoC = AuSqrt(mix(AuSq(center), AuSq(nbAvg), 0.75));

    // ---- 4. long edges: run search, only when a run can exist ----------------------------
    // v4.4 DUAL-HYPOTHESIS RUN FUSION: when the 3x3 field cannot tell horizontal from vertical (30 / 45 / 60 degree
    // edges, eH ~ eV) the old code picked ONE orientation, and neighbouring pixels could pick different ones ->
    // seams and wobble on diagonals. Now both hypotheses are evaluated (the second one only in the ambiguous
    // zone, and only if it can start a run) and fused by confidence; they disagree -> the edge weight is lowered.
    float wRun = 0.0, covRun = 0.0, runUnc = 0.0, ambig = 0.0;
    vec3 cAcross = cOther;
    if (AU_RUN_SEARCH > 0.5 && guardW > 0.1 && T < 2.5)
    {
        float eH = abs((fNW + fN + fNE) - (fSW + fS + fSE));   // rows above / below differ
        float eV = abs((fNE + fE + fSE) - (fNW + fW + fSW));   // columns left / right differ
        bool horz = eH > eV + 0.001 ? true : (eV > eH + 0.001 ? false : (fNW + fN + fNE + fSW + fS + fSE) >= (fNW + fW + fSW + fNE + fE + fSE));
        // v3.5: if the preferred orientation cannot start a run, try the other one
        if (!AuRunEntry(horz, fN, fS, fW, fE, fNW, fNE, fSW, fSE) && AuRunEntry(!horz, fN, fS, fW, fE, fNW, fNE, fSW, fSE)) horz = !horz;
        vec4 fa = vec4(fN, fS, fW, fE);
        vec4 fb = vec4(fNW, fNE, fSW, fSE);
        vec3 cA = cOther, cB2 = cOther;
        float uA = 0.0, uB = 0.0;
        vec2 rA = AuRunModel(horz, uv, tx, subv, wPix, qEff, center, n, s, w, e, fa, fb, cA, uA);
        wRun = rA.y; covRun = rA.x; cAcross = cA; runUnc = uA;
        ambig = 1.0 - smoothstep(0.0, 1.0, abs(eH - eV));
        if (AU_DUAL_RUN > 0.0 && rA.y > 0.0 && ambig > 0.01)
        {
            vec2 rB = AuRunModel(!horz, uv, tx, subv, wPix, qEff, center, n, s, w, e, fa, fb, cB2, uB);
            float bW = rB.y * ambig * AU_DUAL_RUN;
            float tot = rA.y + bW;
            if (bW > 0.0001 && tot > 0.0001)
            {
                float kB = bW / tot;
                covRun = mix(rA.x, rB.x, kB);
                cAcross = mix(cA, cB2, kB);
                runUnc = mix(uA, uB, kB);
                wRun = max(rA.y, bW) * (1.0 - 0.5 * ambig * abs(rA.x - rB.x));
            }
        }
    }
    // ---- 5. v4.6 PCEF-R: 5x5 coherent reconstruction for short / uncertain edges ----------------
    float pcefBlend = 0.0, pcefQuality = 0.0, pcefAlign = 0.0;
    if (AU_PCEF > 0.5 && quality >= 3.0 && guardW > 0.25 && T < 2.5 &&
        cornerKeep < 0.5 && wRun < 0.35 && fitGate > 0.02)
    {
        // The central 3x3 values are already available. Fetch only the outer 16 samples.
        float f_m2n2 = AUF(AuFetch(uv + vec2(-2.0 * tx.x, -2.0 * tx.y)));
        float f_m1n2 = AUF(AuFetch(uv + vec2(-1.0 * tx.x, -2.0 * tx.y)));
        float f_0n2  = AUF(AuFetch(uv + vec2( 0.0,       -2.0 * tx.y)));
        float f_p1n2 = AUF(AuFetch(uv + vec2( 1.0 * tx.x, -2.0 * tx.y)));
        float f_p2n2 = AUF(AuFetch(uv + vec2( 2.0 * tx.x, -2.0 * tx.y)));

        float f_m2n1 = AUF(AuFetch(uv + vec2(-2.0 * tx.x, -1.0 * tx.y)));
        float f_p2n1 = AUF(AuFetch(uv + vec2( 2.0 * tx.x, -1.0 * tx.y)));
        float f_m2c  = AUF(AuFetch(uv + vec2(-2.0 * tx.x,  0.0)));
        float f_p2c  = AUF(AuFetch(uv + vec2( 2.0 * tx.x,  0.0)));
        float f_m2p1 = AUF(AuFetch(uv + vec2(-2.0 * tx.x,  1.0 * tx.y)));
        float f_p2p1 = AUF(AuFetch(uv + vec2( 2.0 * tx.x,  1.0 * tx.y)));

        float f_m2p2 = AUF(AuFetch(uv + vec2(-2.0 * tx.x,  2.0 * tx.y)));
        float f_m1p2 = AUF(AuFetch(uv + vec2(-1.0 * tx.x,  2.0 * tx.y)));
        float f_0p2  = AUF(AuFetch(uv + vec2( 0.0,        2.0 * tx.y)));
        float f_p1p2 = AUF(AuFetch(uv + vec2( 1.0 * tx.x,  2.0 * tx.y)));
        float f_p2p2 = AUF(AuFetch(uv + vec2( 2.0 * tx.x,  2.0 * tx.y)));

        // Row sums provide the area moment; the centre is zero in the centre-colour frame.
        float row_m2 = f_m2n2 + f_m1n2 + f_0n2 + f_p1n2 + f_p2n2;
        float row_m1 = f_m2n1 + fNW + fN + fNE + f_p2n1;
        float row_0  = f_m2c  + fW  + fE + f_p2c;
        float row_p1 = f_m2p1 + fSW + fS + fSE + f_p2p1;
        float row_p2 = f_m2p2 + f_m1p2 + f_0p2 + f_p1p2 + f_p2p2;
        float sum5 = row_m2 + row_m1 + row_0 + row_p1 + row_p2;
        float avg5 = sum5 * 0.04;

        float mx5 =
            (-2.0 * f_m2n2 - f_m1n2 + f_p1n2 + 2.0 * f_p2n2) +
            (-2.0 * f_m2n1 - fNW     + fNE    + 2.0 * f_p2n1) +
            (-2.0 * f_m2c  - fW      + fE     + 2.0 * f_p2c ) +
            (-2.0 * f_m2p1 - fSW     + fSE    + 2.0 * f_p2p1) +
            (-2.0 * f_m2p2 - f_m1p2 + f_p1p2 + 2.0 * f_p2p2);
        float my5 = -2.0 * row_m2 - row_m1 + row_p1 + 2.0 * row_p2;
        vec2 m5 = vec2(mx5, my5);
        float mLen5 = length(m5);

        if (mLen5 > 0.01 && avg5 < 0.5)
        {
            vec2 n5 = m5 / mLen5;
            if (dot(n5, nrm) < 0.0) n5 = -n5;
            // Match the existing axis snap so near-horizontal / vertical edges stay stable.
            if (abs(n5.y) < AU_AXIS_SNAP) n5 = vec2(n5.x < 0.0 ? -1.0 : 1.0, 0.0);
            else if (abs(n5.x) < AU_AXIS_SNAP) n5 = vec2(0.0, n5.y < 0.0 ? -1.0 : 1.0);

            // Least-squares plane fit over the 5x5 occupancy field:
            // f(x,y) ~= avg5 + dot(grad5, vec2(x,y)).
            // Since sum(x*x) = sum(y*y) = 50 on coordinates -2..2,
            // grad5 = m5 / 50. The 50/|m5| factor is essential:
            // the previous projected-box approximation biased the offset
            // toward zero and rejected otherwise coherent edges.
            // Keep the sign: it tells which side of the centre contains
            // the other-colour half-plane.
            float d5 = (0.5 - avg5) * 50.0 / max(mLen5, 0.001);

            // Reject a 5x5 field that cannot be explained by one coherent straight edge.
            float err5 =
                AuPcefErr(f_m2n2,-2.0,-2.0,n5,d5) + AuPcefErr(f_m1n2,-1.0,-2.0,n5,d5) +
                AuPcefErr(f_0n2, 0.0,-2.0,n5,d5) + AuPcefErr(f_p1n2, 1.0,-2.0,n5,d5) +
                AuPcefErr(f_p2n2, 2.0,-2.0,n5,d5) +
                AuPcefErr(f_m2n1,-2.0,-1.0,n5,d5) + AuPcefErr(fNW,-1.0,-1.0,n5,d5) +
                AuPcefErr(fN,0.0,-1.0,n5,d5) + AuPcefErr(fNE,1.0,-1.0,n5,d5) +
                AuPcefErr(f_p2n1,2.0,-1.0,n5,d5) +
                AuPcefErr(f_m2c,-2.0,0.0,n5,d5) + AuPcefErr(fW,-1.0,0.0,n5,d5) +
                AuPcefErr(0.0,0.0,0.0,n5,d5) + AuPcefErr(fE,1.0,0.0,n5,d5) +
                AuPcefErr(f_p2c,2.0,0.0,n5,d5) +
                AuPcefErr(f_m2p1,-2.0,1.0,n5,d5) + AuPcefErr(fSW,-1.0,1.0,n5,d5) +
                AuPcefErr(fS,0.0,1.0,n5,d5) + AuPcefErr(fSE,1.0,1.0,n5,d5) +
                AuPcefErr(f_p2p1,2.0,1.0,n5,d5) +
                AuPcefErr(f_m2p2,-2.0,2.0,n5,d5) + AuPcefErr(f_m1p2,-1.0,2.0,n5,d5) +
                AuPcefErr(f_0p2,0.0,2.0,n5,d5) + AuPcefErr(f_p1p2,1.0,2.0,n5,d5) +
                AuPcefErr(f_p2p2,2.0,2.0,n5,d5);
            err5 *= 0.04;

            float coherent5 = 1.0 - smoothstep(0.04, 0.20, err5);
            // Compare unsigned distances for confidence; retain signed d5 for coverage.
            float position5 = 1.0 - smoothstep(0.45, 1.10, abs(abs(d5) - d));
            float support5 = smoothstep(0.05, 0.20, mLen5 * 0.04);
            pcefAlign = smoothstep(0.45, 0.88, dot(n5, nrm));
            pcefQuality = coherent5 * position5 * support5;
            float runFallback = 1.0 - smoothstep(0.08, 0.45, wRun);
            pcefBlend = clamp(AU_PCEF_STRENGTH * pcefQuality * pcefAlign * runFallback, 0.0, 0.94);

            float cov5 = AuBoxCov(-(d5 - dot(n5, subv)),
                                  0.5 * foot.x * abs(n5.x),
                                  0.5 * foot.y * abs(n5.y));
            cov3 = mix(cov3, cov5, pcefBlend);
            fitGate = max(fitGate, pcefBlend);
        }
    }

    // ---- resolve --------------------------------------------------------------------------
    float wCore = fade * guardW * mix(fitGate, 1.0, wRun) * cGain * lca * (1.0 - AU_CORNER_KEEP * cons * cornerKeep);
    wCore = clamp(wCore * AU_CORE_BOOST, 0.0, 1.0);          // v4.1: confident edges reach full weight
    float wgt = wCore * gain;
    float cov = mix(cov3, covRun, wRun);
    cov = mix(cov, cov * cov * (3.0 - 2.0 * cov), AU_RESOLVE_SMOOTH);   // v4.4: C1 resolve, symmetric, keeps position and ink
    vec3 cBlend = mix(cB, cAcross, wRun);
    vec3 edgeC = AuSqrt(mix(AuSq(center), AuSq(cBlend), cov));
    vec3 filtered = mix(smoothC, edgeC, wgt);
    filtered = mix(filtered, thinC, thinAmt > 0.0 ? thin * fade * gain * (1.0 - wgt) : 0.0);
    filtered = mix(filtered, isoC, isoAmt * (1.0 - wgt));

    if (debugMode && u_setting.z > 7.5)
    {
        // PCEF-R map: red = applied 5x5 blend, green = coherent-fit confidence, blue = normal agreement.
        gl_FragColor = vec4(clamp(pcefBlend, 0.0, 1.0), clamp(pcefQuality, 0.0, 1.0), clamp(pcefAlign, 0.0, 1.0), 1.0);
        return;
    }
    if (debugMode && u_setting.z > 6.5)
    {
        // v4.4: Edge LOD map: red = search reach was reduced (faint edge), green = effective quality / 4
        gl_FragColor = vec4((quality - qEff) / 3.0, qEff * 0.25, 0.0, 1.0);
        return;
    }
    if (debugMode && u_setting.z > 5.5)
    {
        // v4.4: red = dual-hypothesis fusion zone, green = run model weight, blue = ramp widening
        gl_FragColor = vec4(clamp(ambig * wRun, 0.0, 1.0), clamp(wRun, 0.0, 1.0), clamp(runUnc * wRun * 2.0, 0.0, 1.0), 1.0);
        return;
    }
    if (debugMode && u_setting.z > 4.5)
    {
        // red = corner keeping active, green = contrast gain x local contrast adaptation, blue = edge weight
        gl_FragColor = vec4(cornerKeep * fade, cGain * lca * fade, clamp(wgt, 0.0, 1.0), 1.0);
        return;
    }
    if (debugMode && u_setting.z > 3.5)
    {
        // red = isolated pixel (sub-pixel stage), green = thin line (axis or diagonal), blue = edge weight
        gl_FragColor = vec4(clamp(iso * 2.0, 0.0, 1.0), thin * fade, clamp(wgt, 0.0, 1.0), 1.0);
        return;
    }
    if (debugMode && u_setting.z > 2.5)
    {
        // red = edge candidate, green = passed the texture guard, blue = thin line
        gl_FragColor = vec4(1.0, guardW, thin, 1.0);
        return;
    }
    if (debugMode && u_setting.z > 1.5)
    {
        // red = horizontal / vertical edge, blue = 45 degrees, brightness = weight
        float diag = 2.0 * abs(nrm.x * nrm.y);
        gl_FragColor = vec4(vec3(1.0 - diag, 0.25, diag) * clamp(wgt * 2.0, 0.0, 1.0), 1.0);
        return;
    }
    if (debugMode)
    {
        // red = edge found, green = correction applied, blue = long-run model weight
        gl_FragColor = vec4(clamp(range / (edgeT * 2.0), 0.0, 1.0), clamp(wgt, 0.0, 1.0), clamp(wRun, 0.0, 1.0), 1.0);
        return;
    }
    vec3 outC = clamp(filtered + (sharpC - center) * (1.0 - clamp(max(max(wgt, thinAmt), isoAmt), 0.0, 1.0)), 0.0, 1.0);
    // 1-px lines: pick the orientation whose line test is stronger
    if (AU_THIN_MODULE > 0.5)
    {
        float tpMax = qEff >= 3.5 ? 64.0 : (qEff >= 2.5 ? 48.0 : (qEff >= 1.5 ? 24.0 : 16.0));
        // v4.4 exact gate: a horizontal line needs n or s to differ from the centre by more than edgeT (otherwise all
        // three line scores are 0), same for vertical with w / e. Skips 2 fetches + the scoring on every straight edge.
        vec4 tlh = vec4(center, 0.0), tlv = vec4(center, 0.0);
        if (max(dN, dS) >= edgeT) tlh = AuThinLine(uv, tx, true,  center, n, s, edgeT, gain, subv, wPix, tpMax);
        if (max(dW, dE) >= edgeT) tlv = AuThinLine(uv, tx, false, center, w, e, edgeT, gain, subv, wPix, tpMax);
        vec4 tl = tlh.a >= tlv.a ? tlh : tlv;
        outC = mix(outC, tl.rgb, tl.a);
    }
    gl_FragColor = vec4(AuOut(outC), 1.0);
}