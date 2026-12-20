// AMD FidelityFX Contrast Adaptive Sharpening (CAS) — subtle 5-tap LUMA pass
// Compatible with mpv vo=gpu and ANGLE OpenGL ES 3.0 (MIT License).

//!HOOK LUMA
//!BIND HOOKED
//!DESC FidelityFX Contrast Adaptive Sharpening (CAS)
//!WHEN OUTPUT.w OUTPUT.h * LUMA.w LUMA.h * >

#define SHARPNESS 0.25

vec4 hook() {
    float e = HOOKED_texOff(vec2( 0.0,  0.0)).x;
    float b = HOOKED_texOff(vec2( 0.0, -1.0)).x;
    float d = HOOKED_texOff(vec2(-1.0,  0.0)).x;
    float f = HOOKED_texOff(vec2( 1.0,  0.0)).x;
    float h = HOOKED_texOff(vec2( 0.0,  1.0)).x;

    float minL = min(min(b, d), min(f, h));
    minL = min(minL, e);
    float maxL = max(max(b, d), max(f, h));
    maxL = max(maxL, e);

    float dMin = minL;
    float dMax = 1.0 - maxL;
    float amp = clamp(min(dMin, dMax) / max(maxL, 1e-5), 0.0, 1.0);
    amp = sqrt(amp);

    float peak = -1.0 / mix(20.0, 10.0, clamp(SHARPNESS, 0.0, 1.0));
    float w = amp * peak;
    float rcpWeight = 1.0 / (1.0 + 4.0 * w);

    float outL = clamp(((b + d + f + h) * w + e) * rcpWeight, 0.0, 1.0);
    outL = mix(e, outL, 0.45);
    return vec4(outL, 0.0, 0.0, 1.0);
}
