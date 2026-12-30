import Foundation

/// 分开记录片源、用户偏好和 gpu-next 实际采用的输出格式。
struct PlaybackHDR {
    static let preferenceKey = "player.automaticHDR"

    var automatic = UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    var displaySupportsHDR: Bool
    var sourceGamma: String?
    var signalPeak: Double?
    var outputGamma: String?

    /// MoltenVK 会按视频选取输出色彩空间。指定 sRGB 时由 gpu-next 把高光映射到 SDR。
    var targetTRC: String { automatic && displaySupportsHDR ? "auto" : "srgb" }

    private static func isHDR(_ gamma: String?) -> Bool? {
        switch gamma {
        case "pq", "hlg": return true
        case nil, "", "auto", "unknown": return nil
        default: return false
        }
    }

    var isHDRSource: Bool {
        if let hdr = Self.isHDR(sourceGamma) { return hdr }
        // 部分流没有传递函数，只有按参考白归一化的信号峰值。
        guard let signalPeak, signalPeak.isFinite else { return false }
        return signalPeak > 1
    }

    var outputIsHDR: Bool? { Self.isHDR(outputGamma) }

    func badge(inPictureInPicture: Bool) -> String? {
        guard isHDRSource else { return nil }
        if inPictureInPicture || outputIsHDR == false { return "HDR → SDR" }
        return outputIsHDR == true ? "HDR" : "HDR 片源"
    }

    func status(inPictureInPicture: Bool) -> String {
        if inPictureInPicture { return "小窗使用 SDR" }
        if isHDRSource {
            if outputIsHDR == true { return "HDR 输出" }
            if !displaySupportsHDR { return "屏幕仅支持 SDR" }
            return outputIsHDR == false ? "HDR 转 SDR" : "HDR 片源"
        }
        if Self.isHDR(sourceGamma) == false { return "SDR 片源" }
        if !displaySupportsHDR { return "屏幕仅支持 SDR" }
        return automatic ? "跟随片源" : "使用 SDR"
    }
}
