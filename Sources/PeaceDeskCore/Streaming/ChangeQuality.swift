import Foundation

/// 画面大面积变化时把画质压低一点，让这一帧很快发完，停下来再补清楚。
///
/// 省流用的低延迟码控只管长期平均，不理会单帧上限：整屏换内容时它按上一刻的高画质编出 300 KB 以上的一帧，5 Mbps 要发半秒，
/// 期间滚过去的内容又攒成下一张大帧，就这样一直慢下去。
public enum ChangeQuality {
    /// 一次变化最多占用线路多久。
    private static let sendingSeconds = 0.06
    /// 写满代码的画面，量化参数 32 时每个像素占的字节；参数每加 6，大小变成 1/1.65。
    private static let bytesPerPixel = 0.0285, shrinkPerSix = 1.65
    /// 比它小已经看不出差别，不用限制；比它大文字就认不清了，宁可多发一会儿。
    private static let finest = 18.0, coarsest = 38.0

    /// 这一帧的量化参数至少要多大，越大越糊。nil 表示变化不大，不用限制。
    public static func minQuantizer(changedPixels: Double, bitsPerSecond: Int) -> Int? {
        let affordable = Double(bitsPerSecond) / 8 * sendingSeconds
        let quantizer = 32 + 6 * log(max(1, changedPixels) * bytesPerPixel / affordable) / log(shrinkPerSix)
        return quantizer < finest ? nil : Int(min(coarsest, quantizer.rounded(.up)))
    }
}
