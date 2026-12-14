import Cocoa

final class SnappedWindowFitProvider: WindowManagerDelegateProvider {
    private let enabled: () -> Bool
    private let session: () -> SnappedWindowFitSession
    private let resolve: (WindowMoveRequest, SnappedWindowFitOpportunity, SnappedWindowFitSession) -> SnappedWindowFit.Resolution
    private let notifications: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    private struct MoveState {
        weak var element: AccessibilityElement?
        let order: Int
        let fitted: Bool
    }

    private var commandOrder = 0
    private var resetOrder = 0
    private var referenceOrder = 0
    private var staged: (action: WindowAction, order: Int, anchor: SnappedWindowFitOpportunity?)?
    private var inFlight: [ObjectIdentifier: MoveState] = [:]

    init(enabled: @escaping () -> Bool = { Defaults.fitBesideSnappedWindows.enabled },
         session: @escaping () -> SnappedWindowFitSession = { .shared },
         resolve: @escaping (WindowMoveRequest, SnappedWindowFitOpportunity, SnappedWindowFitSession) -> SnappedWindowFit.Resolution = { request, anchor, session in
             SnappedWindowFit.resolve(action: request.calcResult.resultingAction,
                                      window: Window(id: request.windowId, rect: request.currentFrame),
                                      initialTarget: request.calcResult.initialRect, target: request.calcResult.rect,
                                      screenFrame: request.screenFrame, opportunity: anchor, session: session)
         },
         notifications: NotificationCenter = .default) {
        self.enabled = enabled
        self.session = session
        self.resolve = resolve
        self.notifications = notifications
        observers.append(Notification.Name.windowActionWillExecute.onPost(center: notifications) { [weak self] note in
            self?.stage(note.object as? ExecutionParameters)
        })
        observers.append(Notification.Name.windowActionCompleted.onPost(center: notifications) { [weak self] note in
            guard let self, self.enabled(),
                  let completion = note.object as? WindowActionCompletion,
                  let state = self.inFlight.removeValue(forKey: ObjectIdentifier(completion.result.windowElement)),
                  !state.fitted,
                  state.order > self.resetOrder, state.order >= self.referenceOrder else { return }
            self.session().record(result: completion.result, frame: completion.achievedFrame)
            if self.session().current != nil { self.referenceOrder = state.order }
        })
        for name in [Notification.Name.configImported, .fitBesideSnappedWindowsChanged] {
            observers.append(name.onPost(center: notifications) { [weak self] _ in self?.stage(nil) })
        }
    }

    deinit { observers.forEach(notifications.removeObserver) }

    private func stage(_ parameters: ExecutionParameters?) {
        commandOrder += 1
        guard let parameters, enabled() else {
            resetOrder = commandOrder
            staged = nil
            inFlight.removeAll()
            session().clear()
            return
        }
        let anchor = session().take()
        if parameters.action == .restore {
            resetOrder = commandOrder
            staged = nil
            return
        }
        staged = (parameters.action, commandOrder, anchor)
    }

    func delegate(for request: WindowMoveRequest) -> WindowManagerDelegate? {
        guard enabled() else { return nil }
        let order: Int
        let anchor: SnappedWindowFitOpportunity?
        if let pending = staged, pending.action == request.action {
            staged = nil
            order = pending.order
            anchor = pending.anchor
        } else {
            commandOrder += 1
            order = commandOrder
            anchor = session().take()
        }

        let key = ObjectIdentifier(request.windowElement)
        inFlight = inFlight.filter { $0.value.element != nil && $0.value.order > resetOrder }

        guard let anchor, !request.isFixedSize, !request.action.allowedToExtendOutsideCurrentScreenArea,
              request.action.resizes || request.calcResult.rect.size != request.currentFrame.size else {
            inFlight[key] = MoveState(element: request.windowElement, order: order, fitted: false)
            return nil
        }

        switch resolve(request, anchor, session()) {
        case .unchanged:
            inFlight[key] = MoveState(element: request.windowElement, order: order, fitted: false)
            return nil
        case .noRoom:
            return FittedMove(calcResult: request.calcResult, acceptsPlacement: false)
        case .fit(let plan):
            inFlight[key] = MoveState(element: request.windowElement, order: order, fitted: true)
            var result = request.calcResult
            result.initialRect = plan.unpaddedTarget(for: result)
            result.rect = plan.target.screenFlipped
            return FittedMove(calcResult: result)
        }
    }
}

private struct FittedMove: WindowManagerDelegate {
    let calcResult: WindowCalculationResult
    var acceptsPlacement = true
}
