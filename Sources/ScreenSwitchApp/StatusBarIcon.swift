import AppKit
import ScreenSwitchCore

/// 使用原生 AppKit/CoreGraphics 绘制菜单栏模板图标（自动适配浅色/深色菜单栏）。
enum StatusBarIcon {
    static func image(for state: CoordinatorState) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            switch state.topology.state {
            case .extendedMulti:
                drawDualExtendedIcon()
            case .mirroredSingle:
                drawSingleMirroredIcon(isAutoRemote: state.autoSwitchedToSingle || state.toDeskStatus.isBeingRemotelyControlled)
            case .singlePhysical:
                drawSinglePhysicalIcon()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// 扩展双屏（办公模式）：左侧横屏主屏 + 右侧紧凑竖屏副屏轮廓。
    private static func drawDualExtendedIcon() {
        let lineWidth: CGFloat = 1.4

        // 左：横屏主屏
        let leftRect = NSRect(x: 1.5, y: 4.5, width: 11.5, height: 9.0)
        let leftPath = NSBezierPath(roundedRect: leftRect, xRadius: 1.8, yRadius: 1.8)
        leftPath.lineWidth = lineWidth
        leftPath.stroke()

        // 左底座
        let leftStand = NSBezierPath()
        leftStand.lineWidth = lineWidth
        leftStand.lineCapStyle = .round
        leftStand.move(to: NSPoint(x: 5.0, y: 2.3))
        leftStand.line(to: NSPoint(x: 9.5, y: 2.3))
        leftStand.stroke()

        // 右：竖屏/副屏轮廓
        let rightRect = NSRect(x: 15.0, y: 3.0, width: 5.5, height: 12.0)
        let rightPath = NSBezierPath(roundedRect: rightRect, xRadius: 1.5, yRadius: 1.5)
        rightPath.lineWidth = lineWidth
        rightPath.stroke()
    }

    /// 镜像单屏（远程模式）：居中大显示器 + 实心屏幕/镜像重影指示。
    private static func drawSingleMirroredIcon(isAutoRemote: Bool) {
        let lineWidth: CGFloat = 1.45

        // 主显示器外框
        let mainRect = NSRect(x: 3.0, y: 4.5, width: 16.0, height: 10.5)
        let mainPath = NSBezierPath(roundedRect: mainRect, xRadius: 2.0, yRadius: 2.0)
        mainPath.lineWidth = lineWidth
        mainPath.stroke()

        // 底座
        let stand = NSBezierPath()
        stand.lineWidth = lineWidth
        stand.lineCapStyle = .round
        stand.move(to: NSPoint(x: 8.2, y: 2.2))
        stand.line(to: NSPoint(x: 13.8, y: 2.2))
        stand.stroke()

        // 内部状态指示：实心小矩形 / 远程圆点，与扩展双屏一眼区分
        if isAutoRemote {
            // 远程活跃：居中圆点 + 两侧微弧感（简化为清晰实心胶囊点）
            let dotRect = NSRect(x: 9.2, y: 7.9, width: 3.6, height: 3.6)
            NSBezierPath(ovalIn: dotRect).fill()
        } else {
            // 手动单屏：居中实心小方块
            let innerRect = NSRect(x: 8.5, y: 8.1, width: 5.0, height: 3.2)
            NSBezierPath(roundedRect: innerRect, xRadius: 0.8, yRadius: 0.8).fill()
        }
    }

    /// 仅单块物理显示器：简约空心单屏。
    private static func drawSinglePhysicalIcon() {
        let lineWidth: CGFloat = 1.4

        let rect = NSRect(x: 3.5, y: 4.5, width: 15.0, height: 10.0)
        let path = NSBezierPath(roundedRect: rect, xRadius: 2.0, yRadius: 2.0)
        path.lineWidth = lineWidth
        path.stroke()

        let stand = NSBezierPath()
        stand.lineWidth = lineWidth
        stand.lineCapStyle = .round
        stand.move(to: NSPoint(x: 8.5, y: 2.2))
        stand.line(to: NSPoint(x: 13.5, y: 2.2))
        stand.stroke()
    }
}
