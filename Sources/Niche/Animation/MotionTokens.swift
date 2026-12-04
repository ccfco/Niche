import QuartzCore
import SwiftUI

/// 动效统一入口:所有时长/曲线只在这里定义,组件不再写字面量。
///
/// SwiftUI 直接复用系统语义预设(`.smooth` / `.snappy`),不在项目里另造曲线;
/// AppKit 窗口动画没有公开的系统 token,数值在这里与 SwiftUI 档位对齐。
/// 两层渲染管线不同,统一的是节奏与语义,不是同一条曲线实现。
enum MotionTokens {
    // MARK: - SwiftUI(系统预设)

    /// 内容过渡:tab 切换、列表内容更新。
    static let content: Animation = .smooth
    /// 交互反馈:按钮、分段控件、tab 拖拽让位。
    static let feedback: Animation = .snappy
    /// 指针悬停:不回弹,短而直接。
    static let hover: Animation = .easeOut(duration: 0.12)
    /// 滚动定位:比反馈稍慢,避免瞬移感。
    static let scroll: Animation = .easeOut(duration: 0.18)

    // MARK: - AppKit 窗口动画

    /// 瞬态呼出。AppKit 无公开系统 token,沿用原有手感值;调参需以真机观感为准,
    /// 不要凭经验直接抬数值。
    static let panelPresent: TimeInterval = 0.16
    /// 拖着文件靠近:更快迎上,不能与普通呼出同速。
    static let panelPresentDragging: TimeInterval = 0.12
    /// 收回:略快于呼出,收得利落。
    static let panelDismiss: TimeInterval = 0.12
    /// 尺寸重排(改图标大小/窗口偏好)。
    static let panelLayout: TimeInterval = 0.20
    /// Reduce Motion:只淡入,不做几何位移。
    static let reducedPresentFade: TimeInterval = 0.10
    static let reducedDismissFade: TimeInterval = 0.08

    static let presentCurve: CAMediaTimingFunctionName = .easeOut
    static let dismissCurve: CAMediaTimingFunctionName = .easeIn
    static let layoutCurve: CAMediaTimingFunctionName = .easeInEaseOut
}
