/// ThirdFourthCalculation.swift

import Foundation

class ThirdFourthCalculation: WindowCalculation, OrientationAware {
    
    override func calculateRect(_ params: RectCalculationParameters) -> RectResult {

        let visibleFrameOfScreen = params.visibleFrameOfScreen
        guard Defaults.subsequentExecutionMode.value != .none,
            let last = params.lastAction,
            let lastSubAction = last.subAction,
            last.action == .thirdFourth
        else {
            return orientationBasedRect(visibleFrameOfScreen)
        }
        
        if Defaults.subsequentExecutionMode.cyclesQuadrantPositions {
            switch lastSubAction {
            case .leftFourth, .topFourth:
                return WindowCalculationFactory.secondFourthCalculation.orientationBasedRect(visibleFrameOfScreen)
            case .centerLeftFourth, .centerTopFourth:
                return orientationBasedRect(visibleFrameOfScreen)
            case .centerRightFourth, .centerBottomFourth:
                return WindowCalculationFactory.lastFourthCalculation.orientationBasedRect(visibleFrameOfScreen)
            case .rightFourth, .bottomFourth:
                return WindowCalculationFactory.firstFourthCalculation.orientationBasedRect(visibleFrameOfScreen)
            default:
                return orientationBasedRect(visibleFrameOfScreen)
            }
        }

        let calc: SimpleCalc
        switch lastSubAction {
        case .centerRightFourth:
            calc = WindowCalculationFactory.firstThreeFourthsCalculation.landscapeRect
        case .centerBottomFourth:
            calc = WindowCalculationFactory.firstThreeFourthsCalculation.portraitRect
        case .leftThreeFourths:
            calc = WindowCalculationFactory.centerHalfCalculation.landscapeRect
        case .topThreeFourths:
            calc = WindowCalculationFactory.centerHalfCalculation.portraitRect
        default:
            calc = orientationBasedRect
        }
        
        return calc(visibleFrameOfScreen)
    }
        
    func landscapeRect(_ visibleFrameOfScreen: CGRect) -> RectResult {
        var rect = visibleFrameOfScreen
        rect.size.width = floor(visibleFrameOfScreen.width / 4.0)
        rect.origin.x = visibleFrameOfScreen.minX + (rect.width * 2)
        return RectResult(rect, subAction: .centerRightFourth)
    }
    
    func portraitRect(_ visibleFrameOfScreen: CGRect) -> RectResult {
        var rect = visibleFrameOfScreen
        rect.size.height = floor(visibleFrameOfScreen.height / 4.0)
        rect.origin.y = visibleFrameOfScreen.minY + visibleFrameOfScreen.height - (rect.height * 3.0)
        return RectResult(rect, subAction: .centerBottomFourth)
    }
}
