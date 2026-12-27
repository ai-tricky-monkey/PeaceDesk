import simd

/// SwiftPM 不处理 .metal 文件，所以着色器带着源码走，启动时编译。
enum PictureShader {
    /// 和下面 `Picture` 的字段一一对应。
    struct Uniforms {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
        /// 画在目标里的左上角。
        var origin: SIMD2<Float>
        /// 一个目标像素盖住几个画面像素。
        var scale: SIMD2<Float>
        /// 色度像素的中心比亮度像素偏多少，按色度像素算。
        var siting: SIMD2<Float>
        /// 可以读的第一个和最后一个亮度像素。
        var first: SIMD2<Int32>
        var last: SIMD2<Int32>
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Picture {
        float3x3 matrix;
        float3 offset;
        float2 origin, scale, siting;
        int2 first, last;
    };

    vertex float4 pictureVertex(uint id [[vertex_id]]) {
        return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
    }

    // 以 center 为中心、span 宽的方框盖住多少就算多少。方框宽 1 时等于线性插值，正好对准一个像素时就是它本身。
    static float4 average(texture2d<float> plane, float2 center, float2 span, int2 first, int2 last) {
        float2 low = center - span / 2, high = center + span / 2;
        float4 sum = 0;
        float total = 0;
        for (int y = int(floor(low.y)); y < high.y; y++) {
            for (int x = int(floor(low.x)); x < high.x; x++) {
                float2 covered = min(high, float2(x + 1, y + 1)) - max(low, float2(x, y));
                sum += covered.x * covered.y * plane.read(uint2(clamp(int2(x, y), first, last)));
                total += covered.x * covered.y;
            }
        }
        return sum / total;
    }

    static float4 catmullRom(float t) {
        return float4(((2 - t) * t - 1) * t, (3 * t - 5) * t * t + 2, ((4 - 3 * t) * t + 1) * t, (t - 1) * t * t) / 2;
    }

    // 放大时用。线性插值会把小字的边抹开，这个保留得住。
    static float enlarged(texture2d<float> plane, float2 center, int2 first, int2 last) {
        float2 start = floor(center - 0.5), t = center - 0.5 - start;
        float4 across = catmullRom(t.x), down = catmullRom(t.y);
        float sum = 0;
        for (int y = 0; y < 4; y++) {
            for (int x = 0; x < 4; x++) {
                sum += across[x] * down[y] * plane.read(uint2(clamp(int2(start) + int2(x, y) - 1, first, last))).r;
            }
        }
        return sum;
    }

    // 色度只有四分之一的点，直接放大的话，彩色小字的边会糊成一圈。亮度每个像素都有，知道边在哪：
    // 周围的色度点里，谁那一格的亮度和这个像素越接近，谁的份量越大。
    static float2 sharpened(texture2d<float> luma, texture2d<float> chroma, float y, float2 center, float2 siting, int2 first, int2 last) {
        constexpr sampler between(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 plain = average(chroma, center, 1, first, last).rg, low = 1, high = 0;
        int2 start = int2(floor(center - 0.5));
        for (int y = 0; y < 2; y++) {
            for (int x = 0; x < 2; x++) {
                float2 color = chroma.read(uint2(clamp(start + int2(x, y), first, last))).rg;
                low = min(low, color);
                high = max(high, color);
            }
        }
        // 周围颜色都一样，怎么放大都一样。桌面上绝大多数地方到这里为止。
        if (all(high - low < 3.0 / 255)) return plain;
        float2 sum = 0;
        float total = 0, darkest = 1, brightest = 0;
        for (int row = -1; row < 3; row++) {
            for (int column = -1; column < 3; column++) {
                int2 cell = clamp(start + int2(column, row), first, last);
                // 这个色度点管的那一格，亮度平均有多亮。
                float2 middle = (float2(cell) + 0.5 - siting) * 2;
                float light = (luma.sample(between, middle - float2(0.5, 0)).r + luma.sample(between, middle + float2(0.5, 0)).r) / 2;
                darkest = min(darkest, light);
                brightest = max(brightest, light);
                float2 away = center - (float2(start + int2(column, row)) + 0.5);
                float weight = exp(-1.2 * dot(away, away) - 260 * (y - light) * (y - light)) + 1e-6;
                sum += weight * chroma.read(uint2(cell)).rg;
                total += weight;
            }
        }
        // 两种颜色一样亮时亮度帮不上忙，照旧直接放大。
        return mix(plain, sum / total, smoothstep(0.03, 0.12, brightest - darkest));
    }

    fragment float4 pictureFragment(float4 position [[position]], constant Picture &picture [[buffer(0)]],
                                    texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        float2 center = (position.xy - picture.origin) * picture.scale + float2(picture.first);
        float y = any(picture.scale < 1) ? enlarged(luma, center, picture.first, picture.last) : average(luma, center, picture.scale, picture.first, picture.last).r;
        float2 middle = center / 2 + picture.siting;
        float2 color = all(picture.scale <= 1) ? sharpened(luma, chroma, y, middle, picture.siting, picture.first / 2, picture.last / 2)
                                               : average(chroma, middle, max(picture.scale / 2, 1), picture.first / 2, picture.last / 2).rg;
        return float4(picture.matrix * (float3(y, color) + picture.offset), 1);
    }
    """
}
