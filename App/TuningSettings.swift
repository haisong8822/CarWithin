import Foundation

/// 投屏参数档位。
///
/// 做成运行时可选，避免每次调参都要重新编译、走一遍 CI 与签名。
/// 注意：码率、关键帧周期、帧率改动后必须**停止并重新启动投屏**才生效，
/// 因为 `VTCompressionSession` 不支持在会话进行中可靠地修改这三项。
enum TuningPreset: String, CaseIterable {
    /// 默认：与上游 1.0.10 观感接近，码率略高。
    case balanced
    /// 优先跟手：高码率、关键帧稀疏、背压丢帧。
    case smooth
    /// 实验：再加码率、关键帧更稀。仪表解码能力不足时会卡顿或花屏。
    case fast
    /// 实验：极限参数。画面最清晰、关键帧冲击最少，但丢包后最长要 4 秒才自愈。
    case turbo

    var title: String {
        switch self {
        case .balanced: return "均衡"
        case .smooth: return "流畅"
        case .fast: return "极速"
        case .turbo: return "极限"
        }
    }

    var detail: String {
        switch self {
        case .balanced: return "2.5 Mbps、关键帧 1 秒、30 帧，折中"
        case .smooth: return "3 Mbps、关键帧 1.5 秒、30 帧，背压丢帧"
        case .fast: return "4 Mbps、关键帧 2.5 秒、30 帧，丢包恢复变慢"
        case .turbo: return "5 Mbps、关键帧 4 秒、30 帧，最清晰也最脆"
        }
    }

    /// H.264 目标码率（bit/s）。九号 5 寸为 848×480 Baseline。
    var bitrate: Int {
        switch self {
        case .balanced: return 2_500_000
        case .smooth: return 3_000_000
        case .fast: return 4_000_000
        case .turbo: return 5_000_000
        }
    }

    /// 强制 IDR 间隔（秒）。越稀越省码率、画面越稳；但仪表丢包后要等更久才恢复。
    var keyframeInterval: Double {
        switch self {
        case .balanced: return 1.0
        case .smooth: return 1.5
        case .fast: return 2.5
        case .turbo: return 4.0
        }
    }

    var fps: Int { 30 }

    /// 每 8 个包睡 750 微秒的人为限速。实测发送仅 0.3–0.5 ms，全部关闭。
    var throttlesSend: Bool { false }

    /// 背压时是否原地重试（1+2+3+4 ms）。只有均衡档保留，其余宁可丢这一帧。
    var retriesOnBackpressure: Bool { self == .balanced }

    /// 选择弹窗里的紧凑标签，避免标题过长被截断。
    var pickerTitle: String {
        "\(title) · \(bitrate / 1000)kbps · IDR \(keyframeInterval)s · \(fps)fps"
    }

    /// 上位档位才有的风险提示，选中时一并落日志。
    var warning: String? {
        switch self {
        case .balanced, .smooth: return nil
        case .fast: return "丢包后最坏 2.5 秒花屏"
        case .turbo: return "丢包后最坏 4 秒花屏，仪表可能卡顿"
        }
    }
}

enum TuningSettings {
    private static let presetKey = "ninebotTuningPreset"
    private static let fpsKey = "ninebotTuningFPS"

    /// 可选输出帧率。降低帧率是验证"仪表解码排队"最直接的实验：
    /// 若 20 帧比 30 帧更跟手，说明仪表吃不下 30 帧、帧在它内部排队。
    static let fpsOptions = [20, 24, 25, 30]

    static var preset: TuningPreset {
        get {
            // 旧版本存过 conservative，取值失败时回落到默认档，不需要迁移代码。
            guard let raw = UserDefaults.standard.string(forKey: presetKey),
                  let value = TuningPreset(rawValue: raw) else { return .balanced }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: presetKey) }
    }

    /// 实际输出帧率。未单独设置时跟随档位。
    static var fps: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: fpsKey)
            return fpsOptions.contains(stored) ? stored : preset.fps
        }
        set { UserDefaults.standard.set(newValue, forKey: fpsKey) }
    }

    /// 用于日志与设置页回显，确认当前真正生效的参数。
    static var summary: String {
        let value = preset
        return "\(value.title) · \(value.bitrate / 1000)kbps · IDR \(value.keyframeInterval)s · \(fps)fps"
            + (value.throttlesSend ? " · 节流开" : " · 节流关")
            + (value.retriesOnBackpressure ? " · 背压重试" : " · 背压丢帧")
    }
}

/// 右上角遮罩。
///
/// CarPlay 只能渲染进一个矩形区域，无法绕开异形（比如仪表自己画在右上角的速度条）。
/// 所以这里不改变 CarPlay 的布局，而是在**编码前**把右上角那块涂成纯黑：
/// 仪表把速度画在黑块上，看起来就像「挖掉了一个角」，而 CarPlay 的排版不受影响。
enum CornerMask: String, CaseIterable {
    case off
    case s120
    case s150
    case s180
    case s220

    var size: (width: Int, height: Int)? {
        switch self {
        case .off: return nil
        case .s120: return (120, 56)
        case .s150: return (150, 64)
        case .s180: return (180, 80)
        case .s220: return (220, 100)
        }
    }

    var title: String {
        guard let size else { return "关闭" }
        return "\(size.width)×\(size.height)"
    }
}

enum CornerMaskSettings {
    private static let key = "ninebotCornerMask"

    static var current: CornerMask {
        get {
            guard let raw = UserDefaults.standard.string(forKey: key),
                  let value = CornerMask(rawValue: raw) else { return .off }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// 需要涂黑的矩形（输出像素，左上角为原点）。关闭时返回 nil。
    static func rect(outputWidth: Int, outputHeight: Int) -> CGRect? {
        guard let size = current.size else { return nil }
        let width = min(size.width, outputWidth)
        let height = min(size.height, outputHeight)
        guard width > 0, height > 0 else { return nil }
        return CGRect(x: outputWidth - width, y: 0, width: width, height: height)
    }
}
