import SwiftUI

struct ContentView: View {
    let library: NotebookLibrary
    @State private var lowered: Bool
    @State private var pagesOpen = false
    @State private var showPageMenu = false
    @State private var isRenamingPage = false
    @State private var pageRenameDismissTrigger = 0
    @State private var placeholderPages: [MockPage] = [
        MockPage(title: "Page 1"),
        MockPage(title: "Lecture Notes – Week 4 Integrals & Series"),
        MockPage(title: "Page 3"),
        MockPage(title: "Organic Chemistry Lab Mechanism Sketches"),
        MockPage(title: "Page 5"),
        MockPage(title: "Page 6"),
        MockPage(title: "Page 7"),
        MockPage(title: "Page 8"),
        MockPage(title: "Page 9"),
        MockPage(title: "Page 10")
    ]
    @State private var placeholderActivePageIndex = 0
    @State private var canvasActions = CanvasSelectionActions()

    init(library: NotebookLibrary) {
        self.library = library
        _lowered = State(initialValue: library.activeID == nil)
        _problem = State(initialValue: library.startupProblem)
    }
    @State private var pull: CGFloat = 0
    @State private var lastMotion: (time: TimeInterval, velocity: CGFloat)?
    @State private var problem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let overscrollBuffer: CGFloat = 72
    private static let newBookArmThreshold: CGFloat = 160
    private static let newBookDisarmThreshold: CGFloat = 146
    private static let archiveRevealArmThreshold: CGFloat = 112
    private static let archiveRevealDisarmThreshold: CGFloat = 94
    private static let archiveDismissalRemainingTravel: CGFloat = 28
    private static let separatorGap: CGFloat = 16
    private static let focusedBookScale: CGFloat = 1.05

    private var notebooks: [NotebookItem] { library.notebooks }
    @State private var showArchived = false
    @State private var dividerOpacity: Double = 0
    @State private var archiveRevealOffsetX: CGFloat = 0
    @State private var archiveRevealScale: CGFloat = 1
    @State private var archiveRevealOpacity: Double = 1
    @State private var archiveDismissalOpacity: Double = 1
    @State private var archiveRevealGen = 0
    @State private var archivePeekVisible = false
    @State private var archivingBook: (id: UUID, center: CGPoint, scale: CGFloat, opacity: Double)?
    @State private var archivingFrontID: UUID?
    @State private var trayGeneration = 0
    @State private var pressedBookID: UUID?
    @State private var menuBookID: UUID?
    @State private var menuBookIndex: Int?
    @State private var menuBookArchived = false
    @State private var menuVisible = false
    @State private var menuFrame: CGRect = .null
    @State private var menuShowingColors = false
    @State private var menuGeneration = 0
    @State private var dragBook: NotebookDrag?
    @State private var settlingBook: SettlingBookState?
    @State private var fadingBook: (id: UUID, center: CGPoint, opacity: Double)?
    @State private var activeGesture: BookGestureSession?
    @State private var rowGlobalFrame: CGRect = .zero
    @State private var trayGlobalFrame: CGRect = .zero
    @State private var shelfGlobalFrame: CGRect = .zero
    @State private var scrollOffsetX: CGFloat = 0
    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var secondaryScrollAnchorX: CGFloat?
    @State private var pullCreateTracking = false
    @State private var didOverscrollForPullCreate = false
    @State private var newBookArmed = false
    @State private var archiveRevealTracking = false
    @State private var didOverscrollForArchiveReveal = false
    @State private var archiveRevealArmed = false
    @State private var creationReveal: NewBookRevealState?
    @State private var renamingBookID: UUID?
    @State private var renamingText = ""
    @FocusState private var focusedRenameID: UUID?
    @State private var canvasSwitchDirection: Int = 1
    @State private var pendingDelete: (id: UUID, title: String, bookWidth: CGFloat)?

    private var normalCount: Int {
        notebooks.prefix(while: { !$0.isArchived }).count
    }

    private var archivedCount: Int {
        notebooks.count - normalCount
    }

    private func otherNormalCount(excluding sourceIndex: Int) -> Int {
        notebooks.enumerated().reduce(0) { count, entry in
            (entry.offset != sourceIndex && !entry.element.isArchived) ? count + 1 : count
        }
    }

    private func separatorLocalX(normalCount: Int, horizontalSpacing: CGFloat, step: CGFloat) -> CGFloat {
        normalCount > 0
            ? 40 + CGFloat(normalCount) * step - horizontalSpacing / 2 + Self.separatorGap / 2
            : 40 + Self.separatorGap / 2
    }

    private func slotLeftX(for slot: Int, isArchivedSlot: Bool, step: CGFloat, showSeparator: Bool) -> CGFloat {
        40 + CGFloat(slot) * step + ((showSeparator && isArchivedSlot) ? Self.separatorGap : 0)
    }

    private func finalizeArchivedClose(step: CGFloat) {
        guard showArchived else { return }
        showArchived = false
        dividerOpacity = 0
        archiveRevealOffsetX = 0
        archiveRevealScale = 1
        archiveRevealOpacity = 1
        archiveDismissalOpacity = 1
        archiveRevealTracking = false
        didOverscrollForArchiveReveal = false
        archivePeekVisible = false
        archiveRevealArmed = false
        let maxNorm = normalCount > 0
            ? max(0, 40 + CGFloat(normalCount - 1) * step + 136 + 40 - max(320, trayGlobalFrame.width))
            : 0
        if scrollOffsetX > maxNorm {
            scrollPosition.scrollTo(x: maxNorm)
        }
    }

    private func settle(_ down: Bool, travel: CGFloat, velocity: CGFloat = 0, step: CGFloat = 182) {
        if down && !lowered {
            finalizeArchivedClose(step: step)
        }
        trayGeneration += 1
        let gen = trayGeneration
        let remaining = (down ? travel : 0) - ((lowered ? travel : 0) + pull)
        // SwiftUI takes velocity in multiples of the distance left to animate.
        let speed = abs(remaining) > 1 ? min(36, max(-36, velocity / remaining)) : 0
        let motion: Animation = reduceMotion ? .easeOut(duration: 0.12)
            : .interpolatingSpring(duration: 0.46, bounce: down ? 0.24 : 0.08, initialVelocity: speed)
        withAnimation(motion) {
            lowered = down
            if down { pagesOpen = false }
            pull = 0
            if down && showArchived {
                dividerOpacity = 1
                archiveRevealOffsetX = 0
                archiveRevealScale = 1
                archiveRevealOpacity = 1
                archiveDismissalOpacity = 1
            }
        }
        if !down && showArchived {
            withAnimation(.easeOut(duration: reduceMotion ? 0.10 : 0.34), completionCriteria: .logicallyComplete) {
                dividerOpacity = 0
                archiveDismissalOpacity = 0
            } completion: {
                if trayGeneration == gen, !lowered {
                    finalizeArchivedClose(step: step)
                }
            }
        }
        if !down {
            pullCreateTracking = false
            didOverscrollForPullCreate = false
            newBookArmed = false
            archiveRevealTracking = false
            didOverscrollForArchiveReveal = false
            archivePeekVisible = false
            archiveRevealArmed = false
            creationReveal = nil
            dismissMenu()
            commitRename()
            pendingDelete = nil
        }
    }

    private func uniqueNotebookTitle(for desired: String, excluding excludedID: UUID? = nil) -> String {
        let taken = Set(
            notebooks
                .filter { $0.id != excludedID }
                .map { $0.title.lowercased() }
        )
        if !taken.contains(desired.lowercased()) {
            return desired
        }
        var suffix = 1
        while taken.contains("\(desired)\(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(desired)\(suffix)"
    }

    private func createNewNotebook(step: CGFloat) {
        let pullRight = max(0, -scrollOffsetX)
        let title = uniqueNotebookTitle(for: "Untitled")
        let newBook = NotebookItem(title: title)
        if library.activeID != nil { canvasActions.flush?() }
        canvasSwitchDirection = -1
        do {
            try library.add(newBook, openImmediately: true)
        } catch {
            problem = "Couldn’t create the notebook. " + error.localizedDescription
            return
        }

        creationReveal = NewBookRevealState(
            id: newBook.id,
            rowShiftX: pullRight - step,
            bookShiftX: 0,
            bookScale: 1,
            bookOpacity: 1,
            compensateScroll: true
        )
        beginRename(for: newBook.id)

        let revealID = newBook.id
        let anim: Animation = reduceMotion
            ? .easeOut(duration: 0.14)
            : .spring(duration: 0.46, bounce: 0.22)
        DispatchQueue.main.async {
            guard creationReveal?.id == revealID else { return }
            withAnimation(anim, completionCriteria: .removed) {
                creationReveal?.rowShiftX = 0
            } completion: {
                if creationReveal?.id == revealID {
                    creationReveal = nil
                }
            }
        }
    }

    private func saveNotebooks(_ updated: [NotebookItem], activeID: UUID? = nil) -> Bool {
        do {
            try library.replaceNotebooks(updated, activeID: activeID)
            return true
        } catch {
            problem = "Couldn’t save the notebook library. " + error.localizedDescription
            return false
        }
    }

    private func reorderedNotebooks(from index: Int, to slot: Int, archived: Bool) -> [NotebookItem] {
        var updated = notebooks
        var book = updated.remove(at: index)
        book.isArchived = archived
        updated.insert(book, at: slot)
        return updated
    }

    private func openNotebook(_ id: UUID, travel: CGFloat, step: CGFloat) {
        if renamingBookID != nil { commitRename() }
        guard renamingBookID == nil else { return }
        if id != library.activeID {
            canvasActions.flush?()
            if let oldIndex = notebooks.firstIndex(where: { $0.id == library.activeID }),
               let newIndex = notebooks.firstIndex(where: { $0.id == id }) {
                canvasSwitchDirection = newIndex >= oldIndex ? 1 : -1
            } else {
                canvasSwitchDirection = 1
            }
            do {
                try library.open(id)
            } catch {
                problem = "Couldn’t open the notebook. " + error.localizedDescription
                return
            }
        }
        settle(false, travel: travel, step: step)
    }

    private func beginRename(for id: UUID) {
        guard let item = notebooks.first(where: { $0.id == id }) else { return }
        renamingText = item.title
        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0.24)) {
            renamingBookID = id
        }
        dismissMenu()
        DispatchQueue.main.async {
            focusedRenameID = id
        }
    }

    private func commitRename() {
        guard let id = renamingBookID else { return }
        let trimmed = renamingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let index = notebooks.firstIndex(where: { $0.id == id }) {
            var updated = notebooks
            updated[index].title = uniqueNotebookTitle(for: trimmed, excluding: id)
            guard saveNotebooks(updated) else { return }
        }
        focusedRenameID = nil
        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0.20)) {
            renamingBookID = nil
        }
    }

    private func openMenu(for id: UUID) {
        if renamingBookID != nil { commitRename() }
        menuGeneration += 1
        let gen = menuGeneration
        let wasMounted = menuBookID == id
        menuBookID = id
        if let idx = notebooks.firstIndex(where: { $0.id == id }) {
            menuBookIndex = idx
            menuBookArchived = notebooks[idx].isArchived
        }
        menuShowingColors = false
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0.24)
        if wasMounted {
            menuVisible = false
            withAnimation(anim) {
                menuVisible = true
            }
        } else {
            menuVisible = false
            DispatchQueue.main.async {
                guard menuGeneration == gen else { return }
                withAnimation(anim) {
                    menuVisible = true
                }
            }
        }
    }

    private func dismissMenu() {
        guard menuBookID != nil, menuVisible else {
            if !menuVisible {
                menuBookID = nil
                menuBookIndex = nil
                menuBookArchived = false
                menuShowingColors = false
            }
            return
        }
        let closingGen = menuGeneration
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.26, bounce: 0.14)
        withAnimation(anim, completionCriteria: .removed) {
            menuVisible = false
        } completion: {
            if menuGeneration == closingGen, !menuVisible {
                menuBookID = nil
                menuBookIndex = nil
                menuBookArchived = false
                menuShowingColors = false
            }
        }
    }

    private func clearActiveState(for id: UUID) {
        if renamingBookID == id {
            renamingBookID = nil
            focusedRenameID = nil
        }
        if pressedBookID == id {
            pressedBookID = nil
        }
        if creationReveal?.id == id {
            creationReveal = nil
        }
    }

    private func deleteNotebook(for id: UUID, bookWidth: CGFloat) {
        clearActiveState(for: id)
        dismissMenu()
        guard let index = notebooks.firstIndex(where: { $0.id == id }) else { return }
        var updated = notebooks
        updated.remove(at: index)
        var replacementID: UUID?
        if updated.isEmpty {
            let replacement = NotebookItem(title: "Untitled")
            do {
                try InfiniteCanvasView.createBlankCanvas(at: library.canvasURL(for: replacement.id))
            } catch {
                problem = "Couldn’t create a new notebook. " + error.localizedDescription
                return
            }
            updated = [replacement]
            replacementID = replacement.id
            creationReveal = NewBookRevealState(
                id: replacement.id,
                rowShiftX: 0,
                bookShiftX: -(40 + bookWidth),
                bookScale: 1,
                bookOpacity: 1,
                compensateScroll: false
            )
        }
        if library.activeID == id {
            canvasActions.flush?()
            if replacementID != nil {
                canvasSwitchDirection = -1
            } else {
                canvasSwitchDirection = index == 0 ? 1 : -1
            }
        }
        let nextActiveID = replacementID ?? (library.activeID == id ? updated.first?.id : nil)
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)
        let deleted = withAnimation(anim) {
            guard saveNotebooks(updated, activeID: nextActiveID) else { return false }
            if archivedCount == 0 {
                dividerOpacity = 0
                showArchived = false
            }
            return true
        }
        guard deleted else {
            if let replacementID {
                if creationReveal?.id == replacementID { creationReveal = nil }
                try? InfiniteCanvasView.removeCanvas(at: library.canvasURL(for: replacementID))
            }
            return
        }
        if let replacementID {
            let revealAnim: Animation = reduceMotion
                ? .easeOut(duration: 0.14)
                : .spring(duration: 0.46, bounce: 0.22)
            DispatchQueue.main.async {
                guard creationReveal?.id == replacementID else { return }
                withAnimation(revealAnim, completionCriteria: .removed) {
                    creationReveal?.bookShiftX = 0
                } completion: {
                    if creationReveal?.id == replacementID {
                        creationReveal = nil
                    }
                }
            }
        }
        do {
            try InfiniteCanvasView.removeCanvas(at: library.canvasURL(for: id))
        } catch {
            problem = "Couldn’t remove the drawing file. " + error.localizedDescription
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func isBookFocused(_ id: UUID) -> Bool {
        pressedBookID == id || (menuBookID == id && menuVisible) || renamingBookID == id
    }

    private func archiveNotebook(for id: UUID, bookWidth: CGFloat, step: CGFloat, travel: CGFloat) {
        let startScale = isBookFocused(id) && !reduceMotion ? Self.focusedBookScale : 1
        clearActiveState(for: id)
        dismissMenu()
        guard let index = notebooks.firstIndex(where: { $0.id == id }),
              !notebooks[index].isArchived else { return }
        let targetIndex = max(0, normalCount - 1)
        let updated = reorderedNotebooks(from: index, to: targetIndex, archived: true)
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

        if !showArchived {
            let startCenter = slotGlobalCenter(
                for: index,
                isArchivedSlot: false,
                showSeparator: false,
                bookWidth: bookWidth,
                step: step,
                travel: travel
            )
            archivingBook = (id: id, center: startCenter, scale: startScale, opacity: 1)

            guard withAnimation(anim, { saveNotebooks(updated) }) else {
                archivingBook = nil
                return
            }

            let fade: Animation = .easeOut(duration: reduceMotion ? 0.14 : 0.38)
            DispatchQueue.main.async {
                guard archivingBook?.id == id else { return }
                withAnimation(fade, completionCriteria: .removed) {
                    archivingBook?.scale = 1
                    archivingBook?.opacity = 0
                } completion: {
                    if archivingBook?.id == id {
                        archivingBook = nil
                    }
                }
            }
        } else {
            archivingFrontID = id
            guard withAnimation(anim, { saveNotebooks(updated) }) else {
                archivingFrontID = nil
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.46) {
                if archivingFrontID == id {
                    archivingFrontID = nil
                }
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func unarchiveNotebook(for id: UUID) {
        clearActiveState(for: id)
        dismissMenu()
        guard let index = notebooks.firstIndex(where: { $0.id == id }),
              notebooks[index].isArchived else { return }
        let targetIndex = normalCount
        let updated = reorderedNotebooks(from: index, to: targetIndex, archived: false)
        let hidesArchived = archivedCount <= 1
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)
        withAnimation(anim) {
            guard saveNotebooks(updated) else { return }
            if hidesArchived {
                dividerOpacity = 0
                showArchived = false
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func peekVisibleSlice(for pullPastEnd: CGFloat, bookWidth: CGFloat) -> CGFloat {
        let effective = max(0, pullPastEnd - Self.overscrollBuffer)
        let peekDepth = bookWidth * 0.50
        return effective <= peekDepth
            ? effective
            : peekDepth + (effective - peekDepth) * 0.08
    }

    private func revealArchivedOnOverscroll(
        pullPastEnd: CGFloat,
        currentOffsetX: CGFloat,
        bookWidth: CGFloat,
        step: CGFloat,
        viewportWidth: CGFloat
    ) {
        guard archivedCount > 0 else { return }
        archiveRevealGen += 1
        let gen = archiveRevealGen
        archivePeekVisible = false

        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.24)
        if showArchived {
            withAnimation(anim) {
                dividerOpacity = 1
                archiveRevealOffsetX = 0
                archiveRevealScale = 1
                archiveRevealOpacity = 1
            }
            return
        }

        let slice = peekVisibleSlice(for: pullPastEnd, bookWidth: bookWidth)
        let peekScreenLeft = viewportWidth - slice
        let targetScreenLeft = slotLeftX(
            for: normalCount,
            isArchivedSlot: true,
            step: step,
            showSeparator: true
        ) - currentOffsetX
        let startOffset = max(0, peekScreenLeft - targetScreenLeft)

        archiveRevealOffsetX = startOffset
        archiveRevealScale = 0.95
        archiveRevealOpacity = 0.80
        archiveDismissalOpacity = 1
        dividerOpacity = 0
        showArchived = true

        DispatchQueue.main.async {
            guard archiveRevealGen == gen, showArchived else { return }
            withAnimation(anim) {
                dividerOpacity = 1
                archiveRevealOffsetX = 0
                archiveRevealScale = 1
                archiveRevealOpacity = 1
            }
        }
    }

    private func hideArchivedOnBacktrack(
        pullPastEnd: CGFloat,
        currentOffsetX: CGFloat,
        maxNormalOffset: CGFloat,
        bookWidth: CGFloat,
        step: CGFloat,
        viewportWidth: CGFloat
    ) {
        guard showArchived else { return }
        let slice = peekVisibleSlice(for: pullPastEnd, bookWidth: bookWidth)
        let peekScreenLeft = viewportWidth - slice
        let currentScreenLeft = slotLeftX(
            for: normalCount,
            isArchivedSlot: true,
            step: step,
            showSeparator: true
        ) - currentOffsetX
        let endOffset = max(0, peekScreenLeft - currentScreenLeft)
        archiveRevealGen += 1
        let gen = archiveRevealGen

        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.36, bounce: 0.14)
        withAnimation(anim, completionCriteria: .removed) {
            dividerOpacity = 0
            archiveRevealOffsetX = endOffset
            archiveRevealScale = 0.95
            archiveRevealOpacity = 0.80
        } completion: {
            if archiveRevealGen == gen, !archiveRevealArmed {
                let currentPast = scrollOffsetX - maxNormalOffset
                if currentPast > Self.overscrollBuffer {
                    didOverscrollForArchiveReveal = true
                    archivePeekVisible = true
                } else {
                    didOverscrollForArchiveReveal = false
                    archivePeekVisible = false
                }
                showArchived = false
                archiveRevealOffsetX = 0
                archiveRevealScale = 1
                archiveRevealOpacity = 1
            }
        }
    }



    private func settleExpandedArchiveScroll(
        step: CGFloat,
        bookWidth: CGFloat,
        viewportWidth: CGFloat
    ) {
        let count = notebooks.count
        guard count > 0, showArchived else { return }
        let expandedWidth = 40 + CGFloat(count - 1) * step + bookWidth + 40 + Self.separatorGap
        let firstArchivedRight = 40 + CGFloat(normalCount) * step + Self.separatorGap + bookWidth + 40
        let maxExpandedOffset = max(0, expandedWidth - viewportWidth)
        let targetX = min(maxExpandedOffset, max(0, firstArchivedRight - viewportWidth))
        if targetX > scrollOffsetX + 2 {
            let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.24)
            withAnimation(anim) {
                scrollPosition.scrollTo(x: targetX)
            }
        }
    }

    private func updatedDragTarget(
        from drag: NotebookDrag,
        delta: CGSize,
        velocity: CGSize,
        bookHeight: CGFloat,
        horizontalSpacing: CGFloat,
        step: CGFloat
    ) -> NotebookDrag {
        var updated = drag
        updated.offset = delta
        updated.velocity = velocity
        guard showArchived else {
            updated.targetArchived = false
            return updated
        }
        guard abs(delta.height) <= bookHeight * 0.65 else { return updated }
        let otherNormal = otherNormalCount(excluding: drag.sourceIndex)
        let dragCenterLocalX = drag.originCenter.x + delta.width - (trayGlobalFrame.minX - scrollOffsetX)
        let currentNormalCount = updated.targetArchived ? otherNormal : (otherNormal + 1)
        let boundaryX = separatorLocalX(
            normalCount: currentNormalCount,
            horizontalSpacing: horizontalSpacing,
            step: step
        )
        if !updated.targetArchived && dragCenterLocalX > boundaryX {
            updated.targetArchived = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        } else if updated.targetArchived && dragCenterLocalX < boundaryX {
            updated.targetArchived = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        }
        return updated
    }

    private func insertionTarget(
        for drag: NotebookDrag,
        bookWidth: CGFloat,
        step: CGFloat,
        bookHeight: CGFloat,
        respectVerticalThreshold: Bool = true
    ) -> (slot: Int, targetArchived: Bool)? {
        if respectVerticalThreshold && abs(drag.offset.height) > bookHeight * 0.65 {
            return nil
        }
        let otherNormal = otherNormalCount(excluding: drag.sourceIndex)
        let visibleTotal = showArchived ? notebooks.count - 1 : otherNormal
        let otherArchived = max(0, visibleTotal - otherNormal)
        let rowStartX = trayGlobalFrame.minX - scrollOffsetX
        let dragLeftX = drag.originCenter.x + drag.offset.width - rowStartX - bookWidth / 2
        if showArchived && drag.targetArchived {
            let archivedStart = 40 + CGFloat(otherNormal) * step + Self.separatorGap
            let archivedSlot = min(max(Int(((dragLeftX - archivedStart) / step).rounded()), 0), otherArchived)
            return (otherNormal + archivedSlot, true)
        } else {
            let normalSlot = min(max(Int(((dragLeftX - 40) / step).rounded()), 0), otherNormal)
            return (normalSlot, false)
        }
    }

    private func visualSlot(for index: Int, drag: NotebookDrag?, insertionSlot: Int?) -> Int {
        guard let drag else { return index }
        if index == drag.sourceIndex { return index }
        let otherIndex = index < drag.sourceIndex ? index : index - 1
        guard let insertionSlot else { return otherIndex }
        return otherIndex < insertionSlot ? otherIndex : otherIndex + 1
    }

    private func slotGlobalCenter(
        for index: Int,
        isArchivedSlot: Bool,
        showSeparator: Bool,
        bookWidth: CGFloat,
        step: CGFloat,
        travel: CGFloat
    ) -> CGPoint {
        let leftX = slotLeftX(for: index, isArchivedSlot: isArchivedSlot, step: step, showSeparator: showSeparator)
        return CGPoint(
            x: trayGlobalFrame.minX - scrollOffsetX + leftX + bookWidth / 2,
            y: rowGlobalFrame.minY + travel / 2
        )
    }

    private func scrollBookIntoView(
        at index: Int,
        isArchivedSlot: Bool,
        showSeparator: Bool,
        bookWidth: CGFloat,
        step: CGFloat,
        viewportWidth: CGFloat,
        totalRowWidth: CGFloat
    ) {
        let sideMargin: CGFloat = 40
        let bookMinX = slotLeftX(for: index, isArchivedSlot: isArchivedSlot, step: step, showSeparator: showSeparator)
        let bookMaxX = bookMinX + bookWidth
        let visibleMinX = scrollOffsetX
        let visibleMaxX = visibleMinX + viewportWidth
        let maxOffset = max(0, totalRowWidth - viewportWidth)

        let targetX: CGFloat?
        if bookMinX - sideMargin < visibleMinX {
            targetX = max(0, bookMinX - sideMargin)
        } else if bookMaxX + sideMargin > visibleMaxX {
            targetX = min(maxOffset, bookMaxX + sideMargin - viewportWidth)
        } else {
            targetX = nil
        }

        guard let targetX, abs(targetX - visibleMinX) > 1 else { return }
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.42, bounce: 0.18)
        withAnimation(anim) {
            scrollPosition.scrollTo(x: targetX)
        }
    }

    private func handleSecondaryScroll(
        _ pan: UIPanGestureRecognizer,
        viewportWidth: CGFloat,
        totalRowWidth: CGFloat,
        bookWidth: CGFloat,
        step: CGFloat,
        travel: CGFloat,
        showSeparator: Bool
    ) {
        let maxOffset = max(0, totalRowWidth - viewportWidth)
        switch pan.state {
        case .began:
            secondaryScrollAnchorX = scrollOffsetX
            if menuVisible { dismissMenu() }
            if dragBook == nil, let session = activeGesture, pressedBookID == session.id {
                let isArchivedSlot = session.sourceIndex < notebooks.count ? notebooks[session.sourceIndex].isArchived : false
                let currentCenter = slotGlobalCenter(
                    for: session.sourceIndex,
                    isArchivedSlot: isArchivedSlot,
                    showSeparator: showSeparator,
                    bookWidth: bookWidth,
                    step: step,
                    travel: travel
                )
                activeGesture?.startPoint = session.lastPoint
                withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)) {
                    pressedBookID = nil
                    dragBook = NotebookDrag(
                        id: session.id,
                        sourceIndex: session.sourceIndex,
                        originCenter: currentCenter,
                        offset: .zero,
                        velocity: session.velocity,
                        targetArchived: isArchivedSlot
                    )
                }
            }
        case .changed:
            guard let startX = secondaryScrollAnchorX else { return }
            let raw = startX - pan.translation(in: pan.view?.window).x
            let clamped = min(max(raw, 0), maxOffset)
            var transaction = Transaction()
            transaction.isContinuous = true
            withTransaction(transaction) {
                scrollPosition.scrollTo(x: clamped)
            }
        case .ended:
            guard let startX = secondaryScrollAnchorX else { return }
            secondaryScrollAnchorX = nil
            let velocityX = pan.velocity(in: pan.view?.window).x
            let currentX = min(max(startX - pan.translation(in: pan.view?.window).x, 0), maxOffset)
            let projected = min(max(currentX - velocityX * 0.16, 0), maxOffset)
            let remaining = projected - currentX
            let initialVelocity = abs(remaining) > 1 ? min(24, max(-24, -velocityX / remaining)) : 0
            let anim: Animation = reduceMotion
                ? .easeOut(duration: 0.14)
                : .interpolatingSpring(duration: 0.46, bounce: 0.08, initialVelocity: initialVelocity)
            withAnimation(anim) {
                scrollPosition.scrollTo(x: projected)
            }
        default:
            secondaryScrollAnchorX = nil
        }
    }

    private func handleBookGesture(
        _ recognizer: UILongPressGestureRecognizer,
        item: NotebookItem,
        index: Int,
        slotCenter: CGPoint,
        bookWidth: CGFloat,
        bookHeight: CGFloat,
        horizontalSpacing: CGFloat,
        step: CGFloat,
        travel: CGFloat,
        showSeparator: Bool,
        viewportWidth: CGFloat,
        totalRowWidth: CGFloat
    ) {
        let point = recognizer.location(in: recognizer.view?.window)
        let now = CACurrentMediaTime()
        let spring: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

        switch recognizer.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            settlingBook = nil
            activeGesture = BookGestureSession(
                id: item.id,
                sourceIndex: index,
                originCenter: slotCenter,
                startPoint: point,
                lastPoint: point,
                lastTime: now,
                velocity: .zero
            )
            withAnimation(spring) {
                pressedBookID = item.id
            }
            scrollBookIntoView(
                at: index,
                isArchivedSlot: item.isArchived,
                showSeparator: showSeparator,
                bookWidth: bookWidth,
                step: step,
                viewportWidth: viewportWidth,
                totalRowWidth: totalRowWidth
            )
            openMenu(for: item.id)

        case .changed:
            guard var session = activeGesture, session.id == item.id else { return }
            let dt = now - session.lastTime
            if dt > 0.002 {
                let vx = (point.x - session.lastPoint.x) / dt
                let vy = (point.y - session.lastPoint.y) / dt
                session.velocity = CGSize(
                    width: session.velocity.width * 0.35 + vx * 0.65,
                    height: session.velocity.height * 0.35 + vy * 0.65
                )
                session.lastPoint = point
                session.lastTime = now
            }
            activeGesture = session

            let delta = CGSize(width: point.x - session.startPoint.x, height: point.y - session.startPoint.y)
            if let currentDrag = dragBook {
                let updated = updatedDragTarget(
                    from: currentDrag,
                    delta: delta,
                    velocity: session.velocity,
                    bookHeight: bookHeight,
                    horizontalSpacing: horizontalSpacing,
                    step: step
                )
                if updated.targetArchived != currentDrag.targetArchived {
                    withAnimation(spring) {
                        dragBook = updated
                    }
                } else {
                    var transaction = Transaction()
                    transaction.isContinuous = true
                    withTransaction(transaction) {
                        dragBook = updated
                    }
                }
            } else if hypot(delta.width, delta.height) >= 10 {
                dismissMenu()
                pressedBookID = nil
                let currentCenter = slotGlobalCenter(
                    for: session.sourceIndex,
                    isArchivedSlot: item.isArchived,
                    showSeparator: showSeparator,
                    bookWidth: bookWidth,
                    step: step,
                    travel: travel
                )
                let initialDrag = NotebookDrag(
                    id: item.id,
                    sourceIndex: session.sourceIndex,
                    originCenter: currentCenter,
                    offset: .zero,
                    velocity: session.velocity,
                    targetArchived: item.isArchived
                )
                dragBook = updatedDragTarget(
                    from: initialDrag,
                    delta: delta,
                    velocity: session.velocity,
                    bookHeight: bookHeight,
                    horizontalSpacing: horizontalSpacing,
                    step: step
                )
            }

        case .ended:
            if let drag = dragBook, drag.id == item.id {
                let releaseCenter = CGPoint(
                    x: drag.originCenter.x + drag.offset.width,
                    y: drag.originCenter.y + drag.offset.height
                )
                guard lowered else {
                    // Canvas was pulled back up while holding the book: fade it out without reordering.
                    fadingBook = (id: item.id, center: releaseCenter, opacity: 1)
                    withAnimation(spring) {
                        dragBook = nil
                    }
                    pressedBookID = nil
                    activeGesture = nil
                    withAnimation(.easeOut(duration: 0.18), completionCriteria: .removed) {
                        fadingBook = (id: item.id, center: releaseCenter, opacity: 0)
                    } completion: {
                        if fadingBook?.id == item.id {
                            fadingBook = nil
                        }
                    }
                    return
                }

                let target = insertionTarget(
                    for: drag,
                    bookWidth: bookWidth,
                    step: step,
                    bookHeight: bookHeight,
                    respectVerticalThreshold: false
                ) ?? (slot: drag.sourceIndex, targetArchived: item.isArchived)
                let slot = target.slot
                let archivedAfterDrop = target.targetArchived
                let normalAfterDrop = otherNormalCount(excluding: drag.sourceIndex) + (archivedAfterDrop ? 0 : 1)
                let totalArchivedAfterDrop = notebooks.count - normalAfterDrop
                let showSepAfterDrop = showArchived && totalArchivedAfterDrop > 0
                let targetCenter = slotGlobalCenter(
                    for: slot,
                    isArchivedSlot: archivedAfterDrop,
                    showSeparator: showSepAfterDrop,
                    bookWidth: bookWidth,
                    step: step,
                    travel: travel
                )
                let delta = CGSize(
                    width: releaseCenter.x - targetCenter.x,
                    height: releaseCenter.y - targetCenter.y
                )
                let dist = hypot(delta.width, delta.height)
                let speedAlong = dist > 1
                    ? -(drag.velocity.width * delta.width + drag.velocity.height * delta.height) / dist
                    : 0
                let initialVelocity = dist > 1 ? min(28, max(-28, speedAlong / dist)) : 0

                let updated = reorderedNotebooks(from: drag.sourceIndex, to: slot, archived: archivedAfterDrop)
                guard saveNotebooks(updated) else {
                    withAnimation(spring) {
                        dragBook = nil
                        pressedBookID = nil
                        activeGesture = nil
                    }
                    return
                }
                settlingBook = SettlingBookState(id: item.id, slot: slot, offset: delta)
                dragBook = nil
                pressedBookID = nil
                activeGesture = nil

                let settleAnim: Animation = reduceMotion
                    ? .easeOut(duration: 0.14)
                    : .interpolatingSpring(duration: 0.46, bounce: 0.30, initialVelocity: initialVelocity)
                if showArchived && totalArchivedAfterDrop == 0 {
                    withAnimation(spring) {
                        dividerOpacity = 0
                        showArchived = false
                    }
                }
                withAnimation(settleAnim, completionCriteria: .removed) {
                    settlingBook?.offset = .zero
                } completion: {
                    if settlingBook?.id == item.id {
                        settlingBook = nil
                    }
                }
            } else {
                withAnimation(spring) {
                    pressedBookID = nil
                }
                activeGesture = nil
            }

        default:
            withAnimation(spring) {
                pressedBookID = nil
                dragBook = nil
            }
            activeGesture = nil
        }
    }

    private func track(_ pan: UIPanGestureRecognizer, travel: CGFloat, step: CGFloat) {
        // Measure in window coordinates because the canvas itself moves.
        updatePull(pan.state, y: pan.translation(in: pan.view?.window).y,
                   velocity: pan.velocity(in: pan.view?.window).y, travel: travel, step: step)
    }

    private func updatePull(_ state: UIGestureRecognizer.State, y: CGFloat, velocity: CGFloat, travel: CGFloat, step: CGFloat) {
        let start = lowered ? travel : 0
        let dismissalTravel = travel - Self.archiveDismissalRemainingTravel
        let now = CACurrentMediaTime()
        switch state {
        case .began, .changed:
            if state == .began {
                trayGeneration += 1
                if !lowered {
                    // A new pan can interrupt the spring after the tray has committed to closing.
                    finalizeArchivedClose(step: step)
                }
                if pagesOpen {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.30, bounce: 0.10)) {
                        pagesOpen = false
                    }
                }
            }
            lastMotion = (now, velocity)
            let position = max(0, start + y)
            let excess = max(0, position - travel)
            // More resistance as the tray stretches, with a bounded amount of extra travel.
            let limit = max(1, travel * 0.22)
            let stretch = limit * excess / (limit + excess)
            let displacement = min(position, travel) + stretch - start
            var transaction = Transaction()
            transaction.isContinuous = true
            withTransaction(transaction) {
                pull = displacement
                if lowered && showArchived {
                    let upwardTravel = max(0, -displacement)
                    if upwardTravel >= dismissalTravel {
                        finalizeArchivedClose(step: step)
                    } else {
                        let closeProgress = upwardTravel / dismissalTravel
                        dividerOpacity = Double(1 - min(1, closeProgress * 1.4))
                        archiveDismissalOpacity = Double(1 - closeProgress)
                    }
                }
            }
        case .ended:
            if lowered && -y >= dismissalTravel {
                finalizeArchivedClose(step: step)
            }
            // A staggered three-finger lift can leave UIKit's final sample nearly stationary.
            var release = velocity
            if let lastMotion, now - lastMotion.time < 0.05,
               abs(release) < 80, abs(lastMotion.velocity) > 300 {
                release = lastMotion.velocity
            }
            lastMotion = nil
            let direction: CGFloat = lowered ? -1 : 1
            let projected = direction * (y + release * 0.14)
            let change = direction * y >= 24 && projected > travel * 0.4
            let excess = max(0, pull + start - travel)
            let slope = 1 - excess / max(1, travel * 0.22)
            settle(change ? !lowered : lowered, travel: travel, velocity: release * slope * slope, step: step)
        default:
            lastMotion = nil
            settle(lowered, travel: travel, step: step)
        }
    }

    var body: some View {
        ZStack {
            GeometryReader { geometry in
            let bookWidth: CGFloat = 136
            let bookHeight = bookWidth * (373.0 / 259.0)
            let verticalPadding: CGFloat = 28
            let horizontalSpacing: CGFloat = 46
            let step = bookWidth + horizontalSpacing
            let travel = min(geometry.size.height * 0.75, bookHeight + verticalPadding * 2)
            let offset = (lowered ? travel : 0) + pull
            let radius = 30 * min(1, offset / max(1, travel))
            let totalNormalCount = normalCount
            let totalArchivedCount = archivedCount
            let hasArchivedBooks = totalArchivedCount > 0
            let hasSeparator = showArchived && (hasArchivedBooks || dragBook != nil)
            let visibleNotebooks = showArchived ? notebooks : Array(notebooks.prefix(totalNormalCount))
            let visibleCount = visibleNotebooks.count
            let normalRowWidth = totalNormalCount > 0
                ? CGFloat(totalNormalCount) * bookWidth + CGFloat(max(0, totalNormalCount - 1)) * horizontalSpacing + 80
                : 80
            let maxNormalOffset = max(0, normalRowWidth - geometry.size.width)
            let totalRowWidth = visibleCount > 0
                ? 40 + CGFloat(visibleCount - 1) * step + bookWidth + 40 + (hasSeparator ? Self.separatorGap : 0)
                : 80
            let activeInsertion = dragBook.flatMap {
                insertionTarget(for: $0, bookWidth: bookWidth, step: step, bookHeight: bookHeight)
            }
            let visualNormalCount: Int = {
                guard let drag = dragBook else { return totalNormalCount }
                let otherNormal = otherNormalCount(excluding: drag.sourceIndex)
                if let activeInsertion {
                    return activeInsertion.targetArchived ? otherNormal : (otherNormal + 1)
                }
                return otherNormal
            }()
            let sepX = separatorLocalX(
                normalCount: visualNormalCount,
                horizontalSpacing: horizontalSpacing,
                step: step
            )
            let slotAnimation: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

            // The exposed area owns its scroll gestures independently of the tray.
            ScrollView(.horizontal) {
                ZStack(alignment: .leading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if menuVisible { dismissMenu() }
                            if renamingBookID != nil { commitRename() }
                        }

                    if hasSeparator {
                        let sepCompX = creationReveal?.compensateScroll == true ? min(0, scrollOffsetX) : 0
                        let sepRevealShiftX = creationReveal?.rowShiftX ?? 0

                        Capsule()
                            .fill(.white.opacity(0.24))
                            .frame(width: 1.5, height: bookHeight * 0.90)
                            .opacity(dividerOpacity)
                            .offset(x: sepX - 0.75 + sepCompX)
                            .animation(creationReveal != nil ? nil : slotAnimation, value: visualNormalCount)
                            .offset(x: sepRevealShiftX)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }

                    ForEach(Array(visibleNotebooks.enumerated()), id: \.element.id) { index, item in
                        let isFloating = dragBook?.id == item.id || settlingBook?.id == item.id || archivingBook?.id == item.id
                        let slot = visualSlot(for: index, drag: dragBook, insertionSlot: activeInsertion?.slot)
                        let center = slotGlobalCenter(
                            for: index,
                            isArchivedSlot: item.isArchived,
                            showSeparator: hasSeparator,
                            bookWidth: bookWidth,
                            step: step,
                            travel: travel
                        )
                        let leftX = slotLeftX(
                            for: slot,
                            isArchivedSlot: item.isArchived,
                            step: step,
                            showSeparator: hasSeparator
                        )
                        let isRenaming = renamingBookID == item.id
                        let isFocused = isBookFocused(item.id)
                        let isRevealingBook = creationReveal?.id == item.id
                        let rowCompX = creationReveal?.compensateScroll == true ? min(0, scrollOffsetX) : 0
                        let revealShiftX = isRevealingBook
                            ? (creationReveal?.bookShiftX ?? 0)
                            : (creationReveal?.rowShiftX ?? 0)
                        let archiveScale = item.isArchived ? archiveRevealScale : 1
                        let archiveOpacity = item.isArchived ? archiveRevealOpacity * archiveDismissalOpacity : 1
                        let archiveShiftX = item.isArchived ? archiveRevealOffsetX : 0

                        NotebookCard(
                            id: item.id,
                            title: item.title,
                            tint: item.tint,
                            width: bookWidth,
                            showsLabel: item.showsLabel,
                            isRenaming: isRenaming,
                            renamingText: $renamingText,
                            focusedRenameID: $focusedRenameID,
                            onCommitRename: commitRename
                        )
                            .frame(width: bookWidth, height: bookHeight)
                            .contentShape(Rectangle())
                            .scaleEffect(
                                (isFocused && !reduceMotion ? Self.focusedBookScale : 1)
                                * (isRevealingBook ? (creationReveal?.bookScale ?? 1) : 1)
                                * archiveScale
                            )
                            .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: isFocused ? 10 : 0, y: isFocused ? 6 : 0)
                            .opacity(
                                isFloating ? 0 : (isRevealingBook ? (creationReveal?.bookOpacity ?? 1) : 1) * archiveOpacity
                            )
                            .transaction { if isFloating { $0.disablesAnimations = true } }
                            .overlay {
                                NotebookGestureOverlay(
                                    onTap: {
                                        if menuVisible {
                                            dismissMenu()
                                        } else {
                                            openNotebook(item.id, travel: travel, step: step)
                                        }
                                    },
                                    onLongPress: { recognizer in
                                        handleBookGesture(
                                            recognizer,
                                            item: item,
                                            index: index,
                                            slotCenter: center,
                                            bookWidth: bookWidth,
                                            bookHeight: bookHeight,
                                            horizontalSpacing: horizontalSpacing,
                                            step: step,
                                            travel: travel,
                                            showSeparator: hasSeparator,
                                            viewportWidth: geometry.size.width,
                                            totalRowWidth: totalRowWidth
                                        )
                                    }
                                )
                                .allowsHitTesting(!isRenaming)
                            }
                            .transition(.asymmetric(
                                insertion: .identity,
                                removal: archivingBook?.id == item.id
                                    ? .identity
                                    : .scale(scale: 0.72).combined(with: .opacity)
                            ))
                            .offset(x: leftX + rowCompX)
                            .animation(creationReveal != nil ? nil : slotAnimation, value: slot)
                            .animation(creationReveal != nil ? nil : slotAnimation, value: hasSeparator)
                            .offset(x: revealShiftX)
                            .modifier(ArchiveShelfOffset(x: archiveShiftX))
                            .zIndex(archivingFrontID == item.id ? 5 : 0)
                            .accessibilityAction(named: "Open notebook") {
                                openNotebook(item.id, travel: travel, step: step)
                            }
                    }
                }
                .frame(width: max(geometry.size.width, totalRowWidth), height: travel, alignment: .leading)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rowGlobalFrame = $0 }
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { scrollGeometry in
                scrollGeometry.contentOffset.x
            } action: { _, newValue in
                scrollOffsetX = newValue
                let pullRight = max(0, -newValue)
                if lowered && pullCreateTracking {
                    if pullRight > Self.overscrollBuffer {
                        didOverscrollForPullCreate = true
                    } else if !newBookArmed {
                        didOverscrollForPullCreate = false
                    }
                    if !newBookArmed && pullRight >= Self.newBookArmThreshold {
                        newBookArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } else if newBookArmed && pullRight < Self.newBookDisarmThreshold {
                        newBookArmed = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                    }
                } else if pullRight <= Self.overscrollBuffer {
                    didOverscrollForPullCreate = false
                }

                let pullPastEnd = max(0, newValue - maxNormalOffset)
                if lowered && hasArchivedBooks && archiveRevealTracking {
                    if !showArchived {
                        if pullPastEnd > Self.overscrollBuffer {
                            didOverscrollForArchiveReveal = true
                            archivePeekVisible = true
                        } else {
                            didOverscrollForArchiveReveal = false
                            archivePeekVisible = false
                        }
                    }
                    if !archiveRevealArmed && pullPastEnd >= Self.archiveRevealArmThreshold {
                        archiveRevealArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        revealArchivedOnOverscroll(
                            pullPastEnd: pullPastEnd,
                            currentOffsetX: newValue,
                            bookWidth: bookWidth,
                            step: step,
                            viewportWidth: geometry.size.width
                        )
                    } else if archiveRevealArmed && pullPastEnd < Self.archiveRevealDisarmThreshold {
                        archiveRevealArmed = false
                        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
                        hideArchivedOnBacktrack(
                            pullPastEnd: pullPastEnd,
                            currentOffsetX: newValue,
                            maxNormalOffset: maxNormalOffset,
                            bookWidth: bookWidth,
                            step: step,
                            viewportWidth: geometry.size.width
                        )
                    }
                } else if pullPastEnd <= Self.overscrollBuffer || showArchived || !hasArchivedBooks {
                    didOverscrollForArchiveReveal = false
                    archivePeekVisible = false
                }
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                if newPhase == .interacting {
                    if menuVisible { dismissMenu() }
                    if renamingBookID != nil { commitRename() }
                    if creationReveal != nil {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0.20)) {
                            creationReveal = nil
                        }
                    }
                    pullCreateTracking = true
                    didOverscrollForPullCreate = scrollOffsetX < -Self.overscrollBuffer
                    archiveRevealTracking = !showArchived && hasArchivedBooks
                    archiveRevealArmed = false
                    let currentPastEnd = scrollOffsetX - maxNormalOffset
                    if !showArchived && hasArchivedBooks && currentPastEnd > Self.overscrollBuffer {
                        didOverscrollForArchiveReveal = true
                        archivePeekVisible = true
                    } else {
                        didOverscrollForArchiveReveal = false
                        archivePeekVisible = false
                    }
                } else if oldPhase == .interacting {
                    let shouldCreate = newBookArmed
                    let shouldStayRevealed = archiveRevealTracking && archiveRevealArmed && showArchived
                    pullCreateTracking = false
                    newBookArmed = false
                    archiveRevealTracking = false
                    archiveRevealArmed = false
                    if shouldCreate && lowered {
                        didOverscrollForPullCreate = false
                        createNewNotebook(step: step)
                    } else if shouldStayRevealed && lowered {
                        didOverscrollForArchiveReveal = false
                        archivePeekVisible = false
                        settleExpandedArchiveScroll(
                            step: step,
                            bookWidth: bookWidth,
                            viewportWidth: geometry.size.width
                        )
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always, axes: .horizontal)
            .scrollDisabled(pressedBookID != nil || dragBook != nil)
            .frame(height: travel)
            .background(.black)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shelfGlobalFrame = $0 }
            .allowsHitTesting(lowered)

            let pullRight = max(0, -scrollOffsetX)
            let effectivePullRight = max(0, pullRight - Self.overscrollBuffer)
            let pullProgress = min(1, max(0, effectivePullRight / max(1, Self.newBookArmThreshold - Self.overscrollBuffer)))
            if lowered && didOverscrollForPullCreate && effectivePullRight > 0 {
                let peekDepth = bookWidth * 0.50
                let firstSlotLeft = slotLeftX(for: 0, isArchivedSlot: false, step: step, showSeparator: hasSeparator)
                let cueLeftInShelf = newBookArmed ? firstSlotLeft - step : -bookWidth + peekDepth * pullProgress - pullRight
                NewNotebookPullCue(
                    title: uniqueNotebookTitle(for: "Untitled"),
                    tint: NotebookItem.colors[0],
                    bookWidth: bookWidth,
                    bookHeight: bookHeight,
                    progress: pullProgress,
                    armed: newBookArmed
                )
                .opacity(min(1, effectivePullRight / 14))
                .position(x: cueLeftInShelf + bookWidth / 2, y: travel / 2)
                .animation(
                    reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30),
                    value: newBookArmed
                )
                .offset(x: pullRight)
                .zIndex(40)
            }

            let pullPastEnd = max(0, scrollOffsetX - maxNormalOffset)
            let effectivePastEnd = max(0, pullPastEnd - Self.overscrollBuffer)
            let archiveProgress = min(1, max(0, effectivePastEnd / max(1, Self.archiveRevealArmThreshold - Self.overscrollBuffer)))
            if lowered && !showArchived && hasArchivedBooks && didOverscrollForArchiveReveal && archivePeekVisible && effectivePastEnd > 0 {
                let firstArchived = notebooks[totalNormalCount]
                let visibleSlice = peekVisibleSlice(for: pullPastEnd, bookWidth: bookWidth)
                let cardLeftX = geometry.size.width - visibleSlice

                ArchiveOverscrollCue(
                    firstArchived: firstArchived,
                    bookWidth: bookWidth,
                    bookHeight: bookHeight,
                    cardCenterX: cardLeftX + bookWidth / 2,
                    centerY: travel / 2,
                    progress: archiveProgress
                )
                .opacity(min(1, effectivePastEnd / 14))
                .transition(.opacity)
                .zIndex(40)
            }

            if lowered && (pressedBookID != nil || dragBook != nil || secondaryScrollAnchorX != nil) {
                ShelfSecondaryPanOverlay { pan in
                    handleSecondaryScroll(
                        pan,
                        viewportWidth: geometry.size.width,
                        totalRowWidth: totalRowWidth,
                        bookWidth: bookWidth,
                        step: step,
                        travel: travel,
                        showSeparator: hasSeparator
                    )
                }
                .frame(width: geometry.size.width, height: travel)
                .zIndex(45)
            }

            CanvasSurface(
                url: library.activeID.map { library.canvasURL(for: $0) },
                switchDirection: canvasSwitchDirection,
                reveal: { track($0, travel: travel, step: step) },
                onShowPages: {
                    guard !lowered, !pagesOpen else { return }
                    withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.36, bounce: 0.20)) {
                        pagesOpen = true
                    }
                },
                onInteractionBegan: {
                    guard pagesOpen else { return }
                    if isRenamingPage {
                        pageRenameDismissTrigger += 1
                        return
                    }
                    if showPageMenu {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.28, bounce: 0.14)) {
                            showPageMenu = false
                        }
                        return
                    }
                    withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.28, bounce: 0.10)) {
                        pagesOpen = false
                    }
                },
                onError: { problem = $0 },
                canvasActions: canvasActions
            )
            .clipShape(.rect(cornerRadius: radius, style: .circular))
            .overlay(alignment: .top) {
                CanvasRim(radius: radius)
                    .opacity(min(1, offset / 48))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .allowsHitTesting(!lowered)
            .overlay {
                if lowered {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture {
                            if menuVisible {
                                dismissMenu()
                            } else if renamingBookID != nil {
                                commitRename()
                            } else {
                                settle(false, travel: travel, step: step)
                            }
                        }
                        .gesture(ReturnPan { track($0, travel: travel, step: step) })
                        .accessibilityLabel("Return to canvas")
                }
            }
            .modifier(TrayOffset(y: offset))
            .accessibilityAction(named: "Slide canvas down") { settle(true, travel: travel, step: step) }

            if let menuID = menuBookID {
                let liveIndex = menuVisible ? notebooks.firstIndex(where: { $0.id == menuID }) : nil
                if let index = liveIndex ?? menuBookIndex {
                    let isArchivedSlot = liveIndex.map { notebooks[$0].isArchived } ?? menuBookArchived
                    let globalCenter = slotGlobalCenter(
                        for: index,
                        isArchivedSlot: isArchivedSlot,
                        showSeparator: hasSeparator,
                        bookWidth: bookWidth,
                        step: step,
                        travel: travel
                    )
                    let localX = globalCenter.x - trayGlobalFrame.minX
                    let localBottomY = globalCenter.y - trayGlobalFrame.minY + bookHeight / 2
                    let menuWidth: CGFloat = menuShowingColors ? 352 : 256
                    let pointerSize: CGFloat = 10
                    let gap: CGFloat = 6
                    let menuOriginX = min(max(localX - menuWidth / 2, 16), max(16, geometry.size.width - menuWidth - 16))
                    let menuOriginY = localBottomY + gap
                    let pointerX = min(max(localX - menuOriginX, 44), menuWidth - 44)
                    let anchor = UnitPoint(x: pointerX / menuWidth, y: 0)
                    let switchAnim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)
                    let menuBook = notebooks.first(where: { $0.id == menuID })
                    let selectedColor = menuBook?.tint ?? NotebookItem.colors[0]

                    ZStack(alignment: .topLeading) {
                        Color.clear
                            .allowsHitTesting(false)
                        NotebookContextMenu(
                            menuWidth: menuWidth,
                            pointerX: pointerX,
                            pointerSize: pointerSize,
                            showingColors: menuShowingColors,
                            showsLabel: menuBook?.showsLabel ?? true,
                            isArchived: menuBookArchived,
                            colors: NotebookItem.colors,
                            selectedColor: selectedColor,
                            reduceMotion: reduceMotion,
                            onRename: {
                                beginRename(for: menuID)
                            },
                            onToggleLabel: {
                                if let current = notebooks.firstIndex(where: { $0.id == menuID }) {
                                    var updated = notebooks
                                    updated[current].showsLabel.toggle()
                                    let saved = withAnimation(.easeInOut(duration: reduceMotion ? 0.12 : 0.22)) {
                                        saveNotebooks(updated)
                                    }
                                    if saved { dismissMenu() }
                                }
                            },
                            onRecolor: {
                                withAnimation(switchAnim) {
                                    menuShowingColors = true
                                }
                            },
                            onSelectColor: { color in
                                if let current = notebooks.firstIndex(where: { $0.id == menuID }),
                                   let colorIndex = NotebookItem.colors.firstIndex(of: color) {
                                    var updated = notebooks
                                    updated[current].colorIndex = colorIndex
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        _ = saveNotebooks(updated)
                                    }
                                }
                                dismissMenu()
                            },
                            onToggleArchive: {
                                if menuBookArchived {
                                    unarchiveNotebook(for: menuID)
                                } else {
                                    archiveNotebook(
                                        for: menuID,
                                        bookWidth: bookWidth,
                                        step: step,
                                        travel: travel
                                    )
                                }
                            },
                            onDelete: {
                                let title = notebooks.first(where: { $0.id == menuID })?.title ?? "Notebook"
                                dismissMenu()
                                pendingDelete = (id: menuID, title: title, bookWidth: bookWidth)
                            },
                            dismiss: dismissMenu
                        )
                        .scaleEffect(menuVisible ? 1 : (reduceMotion ? 0.94 : 0.01), anchor: anchor)
                        .opacity(menuVisible ? 1 : 0)
                        .offset(x: menuOriginX, y: menuOriginY)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { menuFrame = $0 }
                    }
                    .allowsHitTesting(menuVisible)
                    .zIndex(50)
                }
            }

            if let drag = dragBook,
               let item = notebooks.first(where: { $0.id == drag.id }) {
                let localCenter = CGPoint(
                    x: drag.originCenter.x + drag.offset.width - trayGlobalFrame.minX,
                    y: drag.originCenter.y + drag.offset.height - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth, showsLabel: item.showsLabel)
                    .frame(width: bookWidth, height: bookHeight)
                    .scaleEffect(reduceMotion ? 1.0 : 1.10)
                    .shadow(color: .black.opacity(0.55), radius: 18, y: 12)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            } else if let settling = settlingBook,
                      let item = notebooks.first(where: { $0.id == settling.id }) {
                let targetCenter = slotGlobalCenter(
                    for: settling.slot,
                    isArchivedSlot: item.isArchived,
                    showSeparator: hasSeparator,
                    bookWidth: bookWidth,
                    step: step,
                    travel: travel
                )
                let localTarget = CGPoint(
                    x: targetCenter.x - trayGlobalFrame.minX,
                    y: targetCenter.y - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth, showsLabel: item.showsLabel)
                    .frame(width: bookWidth, height: bookHeight)
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    .offset(settling.offset)
                    .position(localTarget)
                    .allowsHitTesting(false)
                    .zIndex(100)
            } else if let archiving = archivingBook,
                      let item = notebooks.first(where: { $0.id == archiving.id }) {
                let localCenter = CGPoint(
                    x: archiving.center.x - trayGlobalFrame.minX,
                    y: archiving.center.y - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth, showsLabel: item.showsLabel)
                    .frame(width: bookWidth, height: bookHeight)
                    .scaleEffect(archiving.scale)
                    .opacity(archiving.opacity)
                    .shadow(color: .black.opacity(0.28 * archiving.opacity), radius: 10, y: 6)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            } else if let fading = fadingBook,
                      let item = notebooks.first(where: { $0.id == fading.id }) {
                let localCenter = CGPoint(
                    x: fading.center.x - trayGlobalFrame.minX,
                    y: fading.center.y - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth, showsLabel: item.showsLabel)
                    .frame(width: bookWidth, height: bookHeight)
                    .opacity(fading.opacity)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            }
        }
        .contentShape(Rectangle())
        .gesture(ShelfMenuDismissTap(
            shouldDismissAt: { location in
                lowered && menuVisible && shelfGlobalFrame.contains(location) && !menuFrame.contains(location)
            },
            onDismiss: dismissMenu
        ))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { trayGlobalFrame = $0 }
        .onChange(of: focusedRenameID) { _, newValue in
            if newValue == nil, renamingBookID != nil {
                commitRename()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { commitRename() }
        }
        .onChange(of: renamingText) { _, newValue in
            if renamingBookID != nil, newValue.contains("\n") {
                renamingText = newValue.replacingOccurrences(of: "\n", with: "")
                commitRename()
            }
        }
        .background(.black)
        .clipped()
        .ignoresSafeArea()

            if pagesOpen && !lowered {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    PageControlBar(
                        pages: $placeholderPages,
                        activeIndex: $placeholderActivePageIndex,
                        showPageMenu: $showPageMenu,
                        isRenaming: $isRenamingPage,
                        dismissRenameTrigger: pageRenameDismissTrigger,
                        reduceMotion: reduceMotion
                    )
                    .padding(.bottom, isRenamingPage ? 14 : 22)
                }
                .ignoresSafeArea(.container)
                .zIndex(10)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .statusBarHidden(true)
        .alert("Slate", isPresented: Binding(get: { problem != nil },
                                             set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
        .alert(
            "Delete “\(pendingDelete?.title ?? "Notebook")”?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let target = pendingDelete {
                    pendingDelete = nil
                    deleteNotebook(for: target.id, bookWidth: target.bookWidth)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            Text("This notebook and its contents will be permanently deleted.")
        }
    }
}

private struct MockPage: Identifiable, Equatable {
    let id = UUID()
    var title: String
}

private struct PageControlBar: View {
    @Binding var pages: [MockPage]
    @Binding var activeIndex: Int
    @Binding var showPageMenu: Bool
    @Binding var isRenaming: Bool
    let dismissRenameTrigger: Int
    let reduceMotion: Bool

    @State private var showPageList = false
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    @State private var draggingPageID: UUID?
    @State private var dragPageOffsetY: CGFloat = 0
    @State private var dragStartPageIndex: Int?
    @State private var dragStartWindowY: CGFloat = 0
    @State private var lastPageDragEndedAt: TimeInterval = 0

    private var currentTitle: String {
        pages.indices.contains(activeIndex) ? pages[activeIndex].title : "Page 1"
    }

    private func selectIndex(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.28, bounce: 0.16)) {
            activeIndex = index
        }
    }

    private func stepPage(by delta: Int) {
        let targetIndex = activeIndex + delta
        guard pages.indices.contains(targetIndex) else { return }
        if isRenaming {
            saveRenameDraft()
            withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)) {
                activeIndex = targetIndex
                renameText = pages[targetIndex].title
            }
            renameFocused = true
        } else {
            selectIndex(targetIndex)
        }
    }

    private func beginRename() {
        guard pages.indices.contains(activeIndex) else { return }
        renameText = pages[activeIndex].title
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.26, bounce: 0.14)) {
            showPageMenu = false
            isRenaming = true
        }
        DispatchQueue.main.async {
            renameFocused = true
        }
    }

    private func saveRenameDraft() {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, pages.indices.contains(activeIndex) {
            pages[activeIndex].title = trimmed
        }
    }

    private func commitRename() {
        guard isRenaming else { return }
        saveRenameDraft()
        isRenaming = false
        renameFocused = false
    }

    private func deleteCurrentPage() {
        guard pages.indices.contains(activeIndex) else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.30, bounce: 0.16)) {
            showPageMenu = false
            if pages.count <= 1 {
                pages[0] = MockPage(title: "Page 1")
                activeIndex = 0
            } else {
                pages.remove(at: activeIndex)
                activeIndex = min(activeIndex, pages.count - 1)
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    var body: some View {
        let pillShape = Capsule()
        let rowHeight: CGFloat = 46
        let visibleRows = min(pages.count, 6)
        let listHeight = CGFloat(visibleRows) * rowHeight

        VStack(spacing: 10) {
            if showPageMenu {
                pageActionMenu
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.82, anchor: .bottom).combined(with: .opacity))
            } else if showPageList {
                pageListPopout(listHeight: listHeight, rowHeight: rowHeight)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.90, anchor: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 10) {
                Button {
                    stepPage(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(activeIndex > 0 ? 0.92 : 0.32))
                        .frame(width: 56, height: 56)
                        .glassEffect(.clear.tint(.black.opacity(0.28)).interactive(), in: Circle())
                        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(activeIndex <= 0)
                .accessibilityLabel("Previous page")

                CappedWidthLayout(maxWidth: 380) {
                    if isRenaming {
                        Text(renameText.isEmpty ? "Page title" : renameText)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 20)
                            .frame(height: 56)
                            .opacity(0)
                            .accessibilityHidden(true)
                            .overlay {
                                TextField("Page title", text: $renameText)
                                    .focused($renameFocused)
                                    .submitLabel(.done)
                                    .onSubmit { commitRename() }
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                                    .tint(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 56)
                            }
                            .background {
                                Color.black.opacity(0.001)
                                    .contentShape(pillShape)
                                    .onTapGesture {
                                        renameFocused = true
                                    }
                            }
                    } else {
                        Text(currentTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 20)
                            .frame(height: 56)
                            .contentShape(Capsule())
                            .overlay {
                                NotebookGestureOverlay(
                                    onTap: {
                                        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.42, bounce: 0.26)) {
                                            showPageMenu = false
                                            showPageList.toggle()
                                        }
                                    },
                                    onLongPress: { recognizer in
                                        guard recognizer.state == .began else { return }
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.42, bounce: 0.30)) {
                                            showPageList = false
                                            showPageMenu = true
                                        }
                                    }
                                )
                            }
                    }
                }
                .frame(height: 56)
                .clipShape(pillShape)
                .glassEffect(.clear.tint(.black.opacity(0.28)).interactive(), in: pillShape)
                .shadow(color: .black.opacity(0.38), radius: 14, y: 6)

                Button {
                    stepPage(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(activeIndex < pages.count - 1 ? 0.92 : 0.32))
                        .frame(width: 56, height: 56)
                        .glassEffect(.clear.tint(.black.opacity(0.28)).interactive(), in: Circle())
                        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(activeIndex >= pages.count - 1)
                .accessibilityLabel("Next page")
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30), value: currentTitle)
            .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30), value: activeIndex)
        }
        .onChange(of: renameFocused) { _, focused in
            if !focused && isRenaming {
                commitRename()
            }
        }
        .onChange(of: dismissRenameTrigger) { _, _ in
            if isRenaming {
                commitRename()
            }
        }
        .onDisappear {
            if isRenaming { commitRename() }
            showPageMenu = false
        }
    }

    private var pageActionMenu: some View {
        let menuWidth: CGFloat = 112
        let pointerSize: CGFloat = 10
        let shape = PopoverBubbleShape(
            pointerX: menuWidth / 2,
            pointerSize: pointerSize,
            cornerRadius: 32,
            pointsUp: false
        )
        return HStack(spacing: 0) {
            menuIcon("Rename page", systemImage: "pencil", action: beginRename)
            menuIcon("Delete page", systemImage: "trash", destructive: true, action: deleteCurrentPage)
        }
        .padding(8)
        .frame(width: menuWidth, height: 64)
        .padding(.bottom, pointerSize)
        .glassEffect(.clear.tint(.black.opacity(0.28)).interactive(), in: shape)
        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
    }

    private func menuIcon(_ label: String, systemImage: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(destructive ? Color(red: 1, green: 0.38, blue: 0.38) : .white.opacity(0.92))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func pageListPopout(listHeight: CGFloat, rowHeight: CGFloat) -> some View {
        let pointerSize: CGFloat = 10
        let popoutWidth: CGFloat = 296
        let shape = PopoverBubbleShape(
            pointerX: popoutWidth / 2,
            pointerSize: pointerSize,
            cornerRadius: 28,
            pointsUp: false
        )
        let rowSpacing: CGFloat = 4
        let step = rowHeight + rowSpacing
        let maxVisible = min(pages.count, 6)
        let scrollHeight = CGFloat(maxVisible) * rowHeight + CGFloat(max(0, maxVisible - 1)) * rowSpacing

        return ReorderablePageScrollView(
            initialIndex: activeIndex,
            itemCount: pages.count,
            rowHeight: rowHeight,
            rowSpacing: rowSpacing,
            onLongPress: { state, contentPoint, windowPoint in
                handlePageRowLongPress(
                    state: state,
                    contentPoint: contentPoint,
                    windowPoint: windowPoint,
                    rowHeight: rowHeight,
                    rowSpacing: rowSpacing
                )
            }
        ) {
            VStack(spacing: rowSpacing) {
                ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                    let isSelected = index == activeIndex
                    let isDragging = draggingPageID == page.id

                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? .black : .white.opacity(0.60))
                            .frame(width: 24, height: 24)
                            .background {
                                Circle()
                                    .fill(isSelected ? Color.white : Color.white.opacity(0.12))
                            }

                        Text(page.title)
                            .font(.system(size: 15, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.white.opacity(isSelected ? 1.0 : 0.84))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: rowHeight)
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.white.opacity(isDragging ? 0.18 : (isSelected ? 0.12 : 0.0)))
                    }
                    .scaleEffect(isDragging ? 1.03 : 1.0)
                    .offset(y: isDragging ? dragPageOffsetY : 0)
                    .zIndex(isDragging ? 10 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard draggingPageID == nil,
                              CACurrentMediaTime() - lastPageDragEndedAt > 0.15 else { return }
                        selectIndex(index)
                        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.28, bounce: 0.14)) {
                            showPageList = false
                        }
                    }
                }
            }
            .padding(8)
        }
        .frame(width: popoutWidth, height: scrollHeight + 16)
        .padding(.bottom, pointerSize)
        .glassEffect(.clear.tint(.black.opacity(0.28)), in: shape)
        .shadow(color: .black.opacity(0.40), radius: 18, y: 8)
    }

    private func handlePageRowLongPress(
        state: UIGestureRecognizer.State,
        contentPoint: CGPoint,
        windowPoint: CGPoint,
        rowHeight: CGFloat,
        rowSpacing: CGFloat
    ) {
        let step = rowHeight + rowSpacing

        switch state {
        case .began:
            guard !pages.isEmpty else { return }
            let rawIdx = Int(floor((contentPoint.y - 8 + rowSpacing / 2) / step))
            let startIdx = min(max(rawIdx, 0), pages.count - 1)
            dragStartWindowY = windowPoint.y
            dragStartPageIndex = startIdx
            dragPageOffsetY = 0
            withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.22, bounce: 0.18)) {
                draggingPageID = pages[startIdx].id
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        case .changed:
            guard let pageID = draggingPageID,
                  let startIdx = dragStartPageIndex,
                  let currentIdx = pages.firstIndex(where: { $0.id == pageID }) else { return }

            let translationY = windowPoint.y - dragStartWindowY
            var offsetFromCurrent = translationY - CGFloat(currentIdx - startIdx) * step
            if abs(offsetFromCurrent) > step * 0.55 {
                let shiftSlots = Int((offsetFromCurrent / step).rounded())
                let targetIdx = min(max(currentIdx + shiftSlots, 0), pages.count - 1)
                if targetIdx != currentIdx {
                    let activeID = pages.indices.contains(activeIndex) ? pages[activeIndex].id : nil
                    withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.24, bounce: 0.14)) {
                        let moved = pages.remove(at: currentIdx)
                        pages.insert(moved, at: targetIdx)
                        if let activeID, let newActive = pages.firstIndex(where: { $0.id == activeID }) {
                            activeIndex = newActive
                        }
                    }
                    offsetFromCurrent = translationY - CGFloat(targetIdx - startIdx) * step
                    let minOff = -CGFloat(targetIdx) * step - 4
                    let maxOff = CGFloat(pages.count - 1 - targetIdx) * step + 4
                    dragPageOffsetY = min(max(offsetFromCurrent, minOff), maxOff)
                    UISelectionFeedbackGenerator().selectionChanged()
                    return
                }
            }

            let minOff = -CGFloat(currentIdx) * step - 4
            let maxOff = CGFloat(pages.count - 1 - currentIdx) * step + 4
            dragPageOffsetY = min(max(offsetFromCurrent, minOff), maxOff)

        case .ended, .cancelled, .failed:
            if draggingPageID != nil {
                lastPageDragEndedAt = CACurrentMediaTime()
                withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.28, bounce: 0.16)) {
                    draggingPageID = nil
                    dragPageOffsetY = 0
                    dragStartPageIndex = nil
                }
            }

        default:
            break
        }
    }

    private func darkGlassBackground<S: Shape>(in shape: S) -> some View {
        shape.fill(
            LinearGradient(
                colors: [.black.opacity(0.24), .black.opacity(0.36)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }

    private func darkGlassBorder<S: InsettableShape>(in shape: S) -> some View {
        shape.strokeBorder(
            LinearGradient(
                colors: [.white.opacity(0.24), .white.opacity(0.05), .white.opacity(0.14)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            lineWidth: 0.75
        )
    }
}

private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let limited = ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height)
        return child.sizeThatFits(limited)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct NotebookDrag: Equatable {
    let id: UUID
    let sourceIndex: Int
    let originCenter: CGPoint
    var offset: CGSize
    var velocity: CGSize
    var targetArchived: Bool
}

private struct SettlingBookState: Equatable {
    let id: UUID
    var slot: Int
    var offset: CGSize
}

private struct ShelfSecondaryPanOverlay: UIViewRepresentable {
    let onPan: (UIPanGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onPan: (UIPanGestureRecognizer) -> Void

        init(onPan: @escaping (UIPanGestureRecognizer) -> Void) {
            self.onPan = onPan
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            onPan(recognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPan: onPan)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:))
        )
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onPan = onPan
    }
}

private struct NewBookRevealState: Equatable {
    let id: UUID
    var rowShiftX: CGFloat
    var bookShiftX: CGFloat
    var bookScale: CGFloat
    var bookOpacity: Double
    var compensateScroll: Bool
}

private struct BookGestureSession {
    let id: UUID
    let sourceIndex: Int
    let originCenter: CGPoint
    var startPoint: CGPoint
    var lastPoint: CGPoint
    var lastTime: TimeInterval
    var velocity: CGSize
}

private struct NotebookGestureOverlay: UIViewRepresentable {
    var minimumPressDuration: TimeInterval = 0.28
    var allowableMovement: CGFloat = 20
    let onTap: () -> Void
    let onLongPress: (UILongPressGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        var onLongPress: (UILongPressGestureRecognizer) -> Void

        init(onTap: @escaping () -> Void, onLongPress: @escaping (UILongPressGestureRecognizer) -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            if recognizer.state == .ended {
                onTap()
            }
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            onLongPress(recognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPress: onLongPress)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = minimumPressDuration
        longPress.allowableMovement = allowableMovement
        longPress.delegate = context.coordinator

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.require(toFail: longPress)
        tap.delegate = context.coordinator

        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
    }
}

private struct ReorderablePageScrollView<Content: View>: UIViewRepresentable {
    let initialIndex: Int
    let itemCount: Int
    let rowHeight: CGFloat
    let rowSpacing: CGFloat
    let onLongPress: (UIGestureRecognizer.State, CGPoint, CGPoint) -> Void
    @ViewBuilder let content: () -> Content

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var hostController: UIHostingController<Content>
        var onLongPress: (UIGestureRecognizer.State, CGPoint, CGPoint) -> Void
        weak var scrollView: UIScrollView?
        var didInitialScroll = false

        init(
            rootView: Content,
            onLongPress: @escaping (UIGestureRecognizer.State, CGPoint, CGPoint) -> Void
        ) {
            let controller = UIHostingController(rootView: rootView)
            controller.sizingOptions = .intrinsicContentSize
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            controller.view.clipsToBounds = false
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            self.hostController = controller
            self.onLongPress = onLongPress
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard let scrollView else { return }
            switch recognizer.state {
            case .began:
                scrollView.isScrollEnabled = false
            case .ended, .cancelled, .failed:
                scrollView.isScrollEnabled = true
            default:
                break
            }
            let contentPoint = recognizer.location(in: hostController.view)
            let windowPoint = recognizer.location(in: nil)
            onLongPress(recognizer.state, contentPoint, windowPoint)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let scrollView else { return true }
            let panState = scrollView.panGestureRecognizer.state
            return panState != .began && panState != .changed
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if let scrollView, otherGestureRecognizer === scrollView.panGestureRecognizer {
                return gestureRecognizer.state == .possible
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(rootView: content(), onLongPress: onLongPress)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.backgroundColor = .clear
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceVertical = true
        scrollView.clipsToBounds = true
        context.coordinator.scrollView = scrollView

        let hostView = context.coordinator.hostController.view!
        scrollView.addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            hostView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            hostView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            hostView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        ])

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.22
        longPress.allowableMovement = 14
        longPress.delegate = context.coordinator
        scrollView.addGestureRecognizer(longPress)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.hostController.rootView = content()
        context.coordinator.onLongPress = onLongPress

        if !context.coordinator.didInitialScroll {
            context.coordinator.didInitialScroll = true
            DispatchQueue.main.async {
                scrollView.layoutIfNeeded()
                let step = rowHeight + rowSpacing
                let contentHeight = CGFloat(itemCount) * rowHeight + CGFloat(max(0, itemCount - 1)) * rowSpacing + 16
                let visibleHeight = scrollView.bounds.height
                guard visibleHeight > 0, contentHeight > visibleHeight else { return }
                let targetCenterY = 8 + CGFloat(initialIndex) * step + rowHeight / 2
                let maxOffsetY = max(0, contentHeight - visibleHeight)
                let clampedY = min(max(targetCenterY - visibleHeight / 2, 0), maxOffsetY)
                scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
            }
        }
    }
}

private nonisolated struct PopoverBubbleShape: InsettableShape {
    var pointerX: CGFloat
    let pointerSize: CGFloat
    var cornerRadius: CGFloat = 16
    var pointsUp: Bool = true
    var insetAmount: CGFloat = 0

    var animatableData: CGFloat {
        get { pointerX }
        set { pointerX = newValue }
    }

    func inset(by amount: CGFloat) -> PopoverBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let bodyRect = CGRect(
            x: r.minX,
            y: r.minY + pointerSize,
            width: r.width,
            height: max(0, r.height - pointerSize)
        )
        let radius = min(cornerRadius, min(bodyRect.width, bodyRect.height) / 2)
        let pHalfWidth: CGFloat = 10
        let px = min(max(r.minX + pointerX, bodyRect.minX + radius + pHalfWidth), bodyRect.maxX - radius - pHalfWidth)

        var path = Path()
        path.move(to: CGPoint(x: bodyRect.minX + radius, y: bodyRect.minY))
        path.addLine(to: CGPoint(x: px - pHalfWidth, y: bodyRect.minY))
        path.addQuadCurve(
            to: CGPoint(x: px - 1.5, y: r.minY),
            control: CGPoint(x: px - pHalfWidth * 0.36, y: bodyRect.minY - pointerSize * 0.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: px + 1.5, y: r.minY),
            control: CGPoint(x: px, y: r.minY - 1.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: px + pHalfWidth, y: bodyRect.minY),
            control: CGPoint(x: px + pHalfWidth * 0.36, y: bodyRect.minY - pointerSize * 0.5)
        )
        path.addLine(to: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.minY))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.minY + radius),
            radius: radius, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY - radius))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.maxY - radius),
            radius: radius, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.minX + radius, y: bodyRect.maxY))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + radius, y: bodyRect.maxY - radius),
            radius: radius, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + radius))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + radius, y: bodyRect.minY + radius),
            radius: radius, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false
        )
        path.closeSubpath()
        if !pointsUp {
            return path.applying(
                CGAffineTransform(translationX: 0, y: r.minY + r.maxY)
                    .scaledBy(x: 1, y: -1)
            )
        }
        return path
    }
}

private struct NotebookContextMenu: View {
    let menuWidth: CGFloat
    let pointerX: CGFloat
    let pointerSize: CGFloat
    let showingColors: Bool
    let showsLabel: Bool
    let isArchived: Bool
    let colors: [Color]
    let selectedColor: Color
    let reduceMotion: Bool
    let onRename: () -> Void
    let onToggleLabel: () -> Void
    let onRecolor: () -> Void
    let onSelectColor: (Color) -> Void
    let onToggleArchive: () -> Void
    let onDelete: () -> Void
    let dismiss: () -> Void

    var body: some View {
        let shape = PopoverBubbleShape(pointerX: pointerX, pointerSize: pointerSize, cornerRadius: 32)
        let contentTransition: AnyTransition = reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity)

        ZStack {
            if showingColors {
                HStack(spacing: 0) {
                    ForEach(colors.indices, id: \.self) { idx in
                        colorSwatch(colors[idx])
                    }
                }
                .transition(contentTransition)
            } else {
                HStack(spacing: 0) {
                    menuButton("Rename", systemImage: "pencil", action: onRename)
                    menuButton("Recolor", systemImage: "paintpalette", action: onRecolor)
                    menuButton(showsLabel ? "Hide Label" : "Show Label",
                               systemImage: showsLabel ? "tag.slash" : "tag", action: onToggleLabel)
                    menuButton(
                        isArchived ? "Unarchive" : "Archive",
                        systemImage: isArchived ? "arrow.up.bin" : "archivebox",
                        action: onToggleArchive
                    )
                    menuButton("Delete", systemImage: "trash", destructive: true, action: onDelete)
                }
                .transition(contentTransition)
            }
        }
        .padding(8)
        .frame(width: menuWidth, height: 64)
        .clipped()
        .padding(.top, pointerSize)
        .glassEffect(.clear.tint(.black.opacity(0.28)).interactive(), in: shape)
        .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
    }

    private func menuButton(_ label: String, systemImage: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(destructive ? Color(red: 1, green: 0.38, blue: 0.38) : .white.opacity(0.92))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func colorSwatch(_ color: Color) -> some View {
        let isSelected = color == selectedColor
        return Button {
            onSelectColor(color)
        } label: {
            Circle()
                .fill(color.gradient)
                .overlay {
                    Circle().strokeBorder(.white.opacity(isSelected ? 0.95 : 0.36), lineWidth: isSelected ? 2 : 0.8)
                }
                .shadow(color: color.opacity(0.32), radius: 5)
                .frame(width: 32, height: 32)
                .scaleEffect(isSelected ? 1.10 : 1.0)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

private struct NotebookCard: View {
    var id: UUID = UUID()
    let title: String
    let tint: Color
    let width: CGFloat
    var showsLabel: Bool = true
    var isRenaming: Bool = false
    var renamingText: Binding<String>?
    var focusedRenameID: FocusState<UUID?>.Binding?
    var onCommitRename: (() -> Void)?
    @State private var renameSelection: TextSelection?

    var body: some View {
        ZStack(alignment: .top) {
            Image(.notebookPages)
                .resizable()
                .interpolation(.high)
            Image(.notebookCover)
                .resizable()
                .interpolation(.high)
                .colorMultiply(tint)

            Group {
                if isRenaming, let renamingText, let focusedRenameID {
                    TextField("", text: renamingText, selection: $renameSelection, axis: .vertical)
                        .focused(focusedRenameID, equals: id)
                        .submitLabel(.done)
                        .onSubmit { onCommitRename?() }
                        .foregroundStyle(Color(white: 0.14))
                        .multilineTextAlignment(.center)
                        .lineLimit(1...2)
                        .tint(Color(white: 0.2))
                        .transition(.identity)
                        .onAppear {
                            let text = renamingText.wrappedValue
                            renameSelection = TextSelection(range: text.startIndex..<text.endIndex)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) {
                            selectAllIfFocused(from: $0, renamingText: renamingText)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) {
                            selectAllIfFocused(from: $0, renamingText: renamingText)
                        }
                } else {
                    Text(title)
                        .foregroundStyle(Color(white: 0.14))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .transition(.identity)
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
            .frame(width: width * 0.54)
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(red: 0.94, green: 0.92, blue: 0.87))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(.black.opacity(isRenaming ? 0.34 : 0.14), lineWidth: isRenaming ? 0.85 : 0.5)
                    }
                    .shadow(color: .black.opacity(0.24), radius: 1.5, y: 1)
            }
            .opacity(showsLabel || isRenaming ? 1 : 0)
            .animation(nil, value: isRenaming)
            .animation(nil, value: title)
            .offset(x: -width * 0.033, y: width * 0.30)
        }
        .scaledToFit()
        .compositingGroup()
        .accessibilityElement(children: isRenaming ? .contain : .ignore)
        .accessibilityLabel(title)
    }

    private func selectAllIfFocused(from notification: Notification, renamingText: Binding<String>) {
        guard isRenaming,
              let input = notification.object as? (any UIResponder & UITextInput),
              input.isFirstResponder else { return }
        DispatchQueue.main.async {
            guard isRenaming, input.isFirstResponder else { return }
            let text = renamingText.wrappedValue
            renameSelection = TextSelection(range: text.startIndex..<text.endIndex)
            if let allRange = input.textRange(from: input.beginningOfDocument, to: input.endOfDocument) {
                input.selectedTextRange = allRange
            }
        }
    }
}

private struct NewNotebookPullCue: View {
    let title: String
    let tint: Color
    let bookWidth: CGFloat
    let bookHeight: CGFloat
    let progress: CGFloat
    let armed: Bool

    var body: some View {
        let clampedProgress = min(1, max(0, progress))

        NotebookCard(title: title, tint: tint, width: bookWidth)
            .frame(width: bookWidth, height: bookHeight)
            .opacity(armed ? 1.0 : 0.72 + 0.14 * clampedProgress)
            .scaleEffect(armed ? 1.0 : 0.95 + 0.01 * clampedProgress)
            .shadow(color: .black.opacity(armed ? 0.42 : 0.16), radius: armed ? 10 : 4, y: armed ? 6 : 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct ArchiveOverscrollCue: View {
    let firstArchived: NotebookItem
    let bookWidth: CGFloat
    let bookHeight: CGFloat
    let cardCenterX: CGFloat
    let centerY: CGFloat
    let progress: CGFloat

    var body: some View {
        let clampedProgress = min(1, max(0, progress))

        NotebookCard(title: firstArchived.title, tint: firstArchived.tint, width: bookWidth, showsLabel: firstArchived.showsLabel)
            .frame(width: bookWidth, height: bookHeight)
            .opacity(0.66 + 0.16 * clampedProgress)
            .scaleEffect(0.95)
            .shadow(color: .black.opacity(0.18), radius: 5, y: 3)
            .position(x: cardCenterX, y: centerY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// Keep the bottom edge covered if the spring overshoots full screen.
private struct TrayOffset: GeometryEffect {
    var y: CGFloat
    var animatableData: CGFloat {
        get { y }
        set { y = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 0, y: max(0, y)))
    }
}

private struct ArchiveShelfOffset: GeometryEffect {
    private static let overshootLimit: CGFloat = 8

    var x: CGFloat
    var animatableData: CGFloat {
        get { x }
        set { x = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        // Let the spring compress into the shelf gap with increasing resistance.
        let overshoot = max(0, -x)
        let limit = Self.overshootLimit
        let translation = max(0, x) - limit * overshoot / (limit + overshoot)
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

private struct CanvasRim: View {
    let radius: CGFloat

    var body: some View {
        let edge = RoundedRectangle(cornerRadius: radius, style: .circular)
        Color.clear
            .glassEffect(.regular, in: edge)
            .mask(edge.strokeBorder(lineWidth: 1))
            .frame(height: 80)
            .mask(alignment: .top) {
                LinearGradient(stops: [
                    .init(color: .white, location: 0.5),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 36)
            }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.white.opacity(0.30))
                    .frame(width: 60, height: 4)
                    .padding(.top, 11)
            }
    }
}

private struct ReturnPan: UIGestureRecognizerRepresentable {
    let update: (UIPanGestureRecognizer) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 3
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        update(recognizer)
    }
}

private struct ShelfMenuDismissTap: UIGestureRecognizerRepresentable {
    let shouldDismissAt: (CGPoint) -> Bool
    let onDismiss: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var shouldDismissAt: (CGPoint) -> Bool

        init(shouldDismissAt: @escaping (CGPoint) -> Bool) {
            self.shouldDismissAt = shouldDismissAt
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            shouldDismissAt(touch.location(in: gestureRecognizer.view?.window))
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(shouldDismissAt: shouldDismissAt)
    }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let tap = UITapGestureRecognizer()
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        return tap
    }

    func updateUIGestureRecognizer(_ recognizer: UITapGestureRecognizer, context: Context) {
        context.coordinator.shouldDismissAt = shouldDismissAt
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended, shouldDismissAt(recognizer.location(in: recognizer.view?.window)) {
            onDismiss()
        }
    }
}

private struct CanvasSurface: View {
    let url: URL?
    let switchDirection: Int
    let reveal: (UIPanGestureRecognizer) -> Void
    let onShowPages: () -> Void
    let onInteractionBegan: () -> Void
    let onError: (String) -> Void
    let canvasActions: CanvasSelectionActions
    private struct StatusChip: Equatable {
        let id = UUID()
        let title: String
        let systemImage: String
        let isDimmed: Bool
    }

    @State private var selection = ToolSelection()
    @State private var drag: SwitcherDrag?
    @State private var statusChip: StatusChip?
    @State private var menuPosition: CGPoint = .zero
    @State private var isMenuVisible = false
    @State private var canvasSize: CGSize = .zero

    var body: some View {
        InfiniteCanvas(
            url: url,
            switchDirection: switchDirection,
            reveal: reveal,
            onShowPages: onShowPages,
            onInteractionBegan: onInteractionBegan,
            onError: onError,
            selection: selection,
            actions: canvasActions,
            onEdgeDrag: handleDrag,
            onStatusMessage: showStatus,
            onSelectionAnchorChange: { anchor, animated in
                if let anchor {
                    if isMenuVisible && animated {
                        withAnimation(.spring(duration: 0.26, bounce: 0.25)) {
                            menuPosition = anchor
                        }
                    } else {
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            menuPosition = anchor
                        }
                        if !isMenuVisible {
                            isMenuVisible = true
                        }
                    }
                } else {
                    isMenuVisible = false
                }
            }
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
        .overlay(alignment: .topLeading) {
            let width = max(canvasSize.width, 140)
            let height = max(canvasSize.height, 88)
            let clampedX = min(max(menuPosition.x, 70), width - 70)
            let clampedY = min(max(menuPosition.y, 44), height - 44)
            HStack(spacing: 4) {
                Button {
                    canvasActions.copy?()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }

                Divider()
                    .frame(height: 16)
                    .overlay(.white.opacity(0.16))

                Button {
                    canvasActions.delete?()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                Capsule().fill(
                    LinearGradient(
                        colors: [.white.opacity(0.18), .white.opacity(0.05), .white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
            .glassEffect(.clear, in: .capsule)
            .overlay {
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.28), .white.opacity(0.04), .white.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            }
            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            .frame(width: 98, height: 40)
            .scaleEffect(isMenuVisible ? 1 : 0.65, anchor: .top)
            .opacity(isMenuVisible ? 1 : 0)
            .animation(.spring(duration: 0.26, bounce: 0.25), value: isMenuVisible)
            .offset(x: clampedX - 49, y: clampedY - 20)
            .allowsHitTesting(isMenuVisible)
        }
        .overlay {
            ToolSwitcher(drag: drag, committedSelection: selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(drag == nil)
        }
            .overlay(alignment: .top) {
                if let statusChip {
                    HStack(spacing: 7) {
                        Image(systemName: statusChip.systemImage)
                            .font(.system(size: 13, weight: .semibold))
                        Text(statusChip.title)
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(statusChip.isDimmed ? 0.36 : 0.92))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background {
                        Capsule().fill(
                            LinearGradient(
                                colors: [.white.opacity(0.18), .white.opacity(0.05), .white.opacity(0.12)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                    .glassEffect(.clear, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .white.opacity(0.04), .white.opacity(0.16)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                    }
                    .opacity(statusChip.isDimmed ? 0.65 : 1)
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                    .padding(.top, 24)
                    .allowsHitTesting(false)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                    .id(statusChip.id)
                }
            }
            .animation(.spring(duration: 0.3, bounce: 0.25), value: statusChip)
            .task(id: statusChip?.id) {
                guard let current = statusChip else { return }
                try? await Task.sleep(for: .milliseconds(1150))
                if !Task.isCancelled, statusChip?.id == current.id {
                    statusChip = nil
                }
            }
            .ignoresSafeArea()
            .statusBarHidden(true)
    }

    private func showStatus(_ title: String, _ systemImage: String, _ isDimmed: Bool) {
        statusChip = StatusChip(title: title, systemImage: systemImage, isDimmed: isDimmed)
    }

    private func handleDrag(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: gesture.view)
        if gesture.state == .began {
            let delta = gesture.translation(in: gesture.view)
            drag = SwitcherDrag(selection: selection, origin: CGPoint(x: point.x - delta.x, y: point.y - delta.y))
        }
        switch gesture.state {
        case .began, .changed:
            drag?.move(to: point)
        case .ended:
            guard var finished = drag else { return }
            finished.release(at: point, velocityY: gesture.velocity(in: gesture.view).y)
            selection = finished.selection
            guard finished.isCoasting else {
                drag = nil
                return
            }

            let released = finished
            withAnimation(.timingCurve(0.18, 0.65, 0.3, 1, duration: 0.42), completionCriteria: .removed) {
                drag = released
            } completion: {
                // A new edge drag can interrupt the glide.
                if drag?.id == released.id { drag = nil }
            }
        default:
            drag = nil
        }
    }
}

#Preview {
    ContentView(library: NotebookLibrary(directory: URL.temporaryDirectory.appending(path: UUID().uuidString)))
        .preferredColorScheme(.dark)
}
