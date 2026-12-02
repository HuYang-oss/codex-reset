import SwiftUI

/// 全 App 共用的动效令牌。只用于真实状态变化，不用于输入、搜索或定时刷新。
enum Motion {
    static let instantDuration: Double = 0.10
    static let standardDuration: Double = 0.18
    static let structuralDuration: Double = 0.24

    /// 悬停、按下等即时反馈。
    static func feedback(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: instantDuration)
    }

    /// 列表增删、状态文字和一般布局变化。
    static func state(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: standardDuration)
    }

    /// 展开/收起等结构性变化；不使用回弹。
    static func structural(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: structuralDuration)
    }
}

/// 状态文字变化时做短交叉淡入。倒计时和百分比不要使用它。
struct CrossfadeText: View {
    let text: String
    let font: Font
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Text(text)
                .font(font)
                .id(text)
                .transition(.opacity)
        }
        .animation(Motion.state(reduceMotion: reduceMotion), value: text)
    }
}
