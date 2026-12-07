import Foundation

/// 投屏参数档位。
///
/// 做成运行时可选，避免每次调参都要重新编译、走一遍 CI 与签名。
/// 注意：码率、关键帧周期、帧率改动后必须**停止并重新启动投屏**才生效，
/// 因为 `VTCompressionSession` 不支持在会话进行中可靠地修改这三项。
enum TuningPreset: String, CaseIterable {
    /// 最保守：低码率、关键帧密集、帧率 24。链路差时优先保证不断流。
    case conservative
    /// 默认：与上游 1.0.10 的观感接近，但码率略有提高。
    case balanced
    /// 优先跟手：高码率、关键帧稀疏、不节流、背压直接丢帧。
    case smooth

    var title: String {
        switch self {
        case .conservative: return "保守"
        case .balanced: return "均衡"
        case .smooth: return "流畅"
        }
    }

    var detail: String {
        switch self {
        case .conservative: return "低码率、关键帧 0.5 秒、24 帧，抗弱网优先"
        case .balanced: return "2.5 Mbps、关键帧 1 秒、30 帧，折中"
        case .smooth: return "3 Mbps、关键帧 1.5 秒、30 帧，丢包后恢复变慢"
        }
    }

    /// H.264 目标码率（bit/s）。九号 5 寸为 848×480 Baseline。
    var bitrate: Int {
        switch self {
        case .conservative: return 1_500_000
        case .balanced: return 2_500_000
        case .smooth: return 3_000_000
        }
    }

    /// 强制 IDR 间隔（秒）。越稀越省码率、画面越稳；但仪表丢包后要等更久才恢复。
    var keyframeInterval: Double {
        switch self {
        case .conservative: return 0.5
        case .balanced: return 1.0
        case .smooth: return 1.5
        }
    }

    var fps: Int {
        switch self {
        case .conservative: return 24
        case .balanced: return 30
        case .smooth: return 30
        }
    }

    /// 选择弹窗里的紧凑标签，避免标题过长被截断。
    var pickerTitle: String {
        "\(title) · \(bitrate / 1000)kbps · IDR \(keyframeInterval)s · \(fps)fps"
    }

    /// 每 8 个包睡 750 微秒的人为限速。只有保守档保留。
    var throttlesSend: Bool { self == .conservative }

    /// 背压时是否原地重试（1+2+3+4 ms）。流畅档关掉，宁可丢这一帧也不让延迟累积。
    var retriesOnBackpressure: Bool { self != .smooth }
}

enum TuningSettings {
    private static let presetKey = "ninebotTuningPreset"

    static var preset: TuningPreset {
        get {
            guard let raw = UserDefaults.standard.string(forKey: presetKey),
                  let value = TuningPreset(rawValue: raw) else { return .balanced }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: presetKey) }
    }

    /// 用于日志与设置页回显，确认当前真正生效的参数。
    static var summary: String {
        let value = preset
        return "\(value.title) · \(value.bitrate / 1000)kbps · IDR \(value.keyframeInterval)s · \(value.fps)fps"
            + (value.throttlesSend ? " · 节流开" : " · 节流关")
            + (value.retriesOnBackpressure ? " · 背压重试" : " · 背压丢帧")
    }
}
