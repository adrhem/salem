#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// The visualizers' phosphor (plan D24), as a SwiftUI layer effect. What's lit gains a soft halo of its own color, up to
/// `radius` points away, as bright as `strength` (0 to 1) makes it; with a scanline `period` (in points; 0 for none),
/// the lower half of each band is dimmed, as on a CRT. One pass: 24 samples in three rings around each point, turned by
/// an angle random to the point, so the rings blur into a halo instead of showing as copies of the trace.
[[stitchable]] half4 phosphor(float2 position, SwiftUI::Layer layer, float radius, float strength, float period) {
    half4 color = layer.sample(position);
    if (strength > 0) {
        float turn = fract(sin(dot(position, float2(12.9898, 78.233))) * 43758.5453) * M_PI_F / 4;
        half4 halo = 0;
        for (int ring = 1; ring <= 3; ring++) {
            float distance = radius * ring / 3;
            half weight = half(4 - ring);  // nearer rings count more
            for (int step = 0; step < 8; step++) {
                float angle = turn + step * M_PI_F / 4;
                halo += weight * layer.sample(position + distance * float2(cos(angle), sin(angle)));
            }
        }
        // The weights add up to 48. Colors are premultiplied, so adding them and clamping keeps them valid.
        color = min(color + halo / 48 * half(strength) * 4, half4(1));
    }
    if (period > 0 && fract(position.y / period) >= 0.5) {
        color *= 0.6h;
    }
    return color;
}
