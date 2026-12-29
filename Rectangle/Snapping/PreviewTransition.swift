import Cocoa
import QuartzCore

/// Shared geometry timing for target-zone previews.
enum WindowPreviewDeceleration {
    static let duration: TimeInterval = 0.20

    static var timingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.1, 0.9, 0.2, 1)
    }

    static func value(at time: Double) -> CGFloat {
        let x = min(1, max(0, time))
        if x == 0 || x == 1 { return CGFloat(x) }
        func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        var lower = 0.0, upper = 1.0
        for _ in 0..<40 {
            let t = (lower + upper) / 2
            if bezier(t, 0.1, 0.2) < x { lower = t } else { upper = t }
        }
        return CGFloat(bezier((lower + upper) / 2, 0.9, 1))
    }
}

enum PreviewLayerTransition {
    static let deceleration = CAMediaTimingFunction(controlPoints: 1 / 3, 1, 2 / 3, 1)
    static let smoothstep = CAMediaTimingFunction(controlPoints: 1 / 3, 0, 2 / 3, 1)

    static func set(_ layer: CALayer, _ key: String, to value: Any, duration: TimeInterval,
                    timing: CAMediaTimingFunction = WindowPreviewDeceleration.timingFunction) {
        let animationKey = "preview." + key
        let current = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: key)
        layer.removeAnimation(forKey: animationKey)
        if duration > 0 {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = current
            animation.toValue = value
            animation.duration = duration
            animation.timingFunction = timing
            layer.add(animation, forKey: animationKey)
        }
        CATransaction.commit()
    }
}

/// Cancelling a fade invalidates its completion before removing the animation.
final class PreviewOpacityAnimation {
    private weak var layer: CALayer?
    private var generation = UUID()
    private(set) var isAnimating = false

    func cancel() {
        generation = UUID()
        isAnimating = false
        if let layer {
            let opacity = layer.presentation()?.opacity ?? layer.opacity
            PreviewLayerTransition.set(layer, "opacity", to: opacity, duration: 0)
        }
    }

    func set(_ layer: CALayer, to opacity: CGFloat, duration: TimeInterval,
             timing: CAMediaTimingFunction = PreviewLayerTransition.deceleration,
             completion: (() -> Void)? = nil) {
        cancel()
        self.layer = layer
        let generation = generation
        guard duration > 0, abs(CGFloat(layer.opacity) - opacity) > 0.001 else {
            PreviewLayerTransition.set(layer, "opacity", to: Float(opacity), duration: 0)
            completion?()
            return
        }
        isAnimating = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.isAnimating = false
                completion?()
            }
        }
        PreviewLayerTransition.set(layer, "opacity", to: Float(opacity), duration: duration, timing: timing)
        CATransaction.commit()
    }
}
