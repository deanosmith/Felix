import AppKit
import ApplicationServices
import Carbon
import OSLog

let felixSyntheticEventTag: Int64 = 0x46_45_4C_49_58

struct TextSnapshot {
    let element: AXUIElement
    let processID: pid_t
    let selection: NSRange
    let selectionMarkers: AXTextMarkerRange?
    let contextStart: Int
    let text: String

    var caretOffset: Int { selection.location - contextStart }
}

struct OpaqueTextTarget {
    let element: AXUIElement
    let processID: pid_t
}

enum FocusedFieldState {
    case readable(TextSnapshot)
    case opaque(OpaqueTextTarget)
    case unavailable
}

enum TextReplacementResult {
    case unchanged
    case unconfirmed
    case applied(snapshot: TextSnapshot, bounds: CGRect?)
}

enum TextSelectionResult {
    case caret(Int)
    case changed
    case unavailable
}

@MainActor
final class AccessibilityTextClient {
    private struct PendingSelection {
        let snapshot: TextSnapshot
        let originalRange: NSRange
        let replacementRange: NSRange
        let replacementContext: String
        let caret: Int
        var writeWasSubmitted = false
    }

    private let systemWide = AXUIElementCreateSystemWide()
    private let applicationFilter: ApplicationFilter
    private let accessibilityLog = Logger(subsystem: "local.deanmsmith.Felix", category: "Accessibility")
    private var accessibilityRequests: [pid_t: TimeInterval] = [:]
    private var preparedProcesses: Set<pid_t> = []
    private var pendingSelections: [PendingSelection] = []
    private var replacementIsInFlight = false
    private(set) var failureReason: String?
    var hasAccessibilityAccess = false

    init(applicationFilter: ApplicationFilter) {
        self.applicationFilter = applicationFilter
        AXUIElementSetMessagingTimeout(systemWide, 0.04)
    }

    func allows(_ application: NSRunningApplication) -> Bool {
        application.processIdentifier != ProcessInfo.processInfo.processIdentifier
            && applicationFilter.allows(application.bundleIdentifier)
    }

    func snapshot(expectedPID: pid_t? = nil) -> TextSnapshot? {
        guard case let .readable(snapshot) = fieldState(expectedPID: expectedPID) else { return nil }
        return snapshot
    }

    func fieldState(expectedPID: pid_t? = nil) -> FocusedFieldState {
        guard recoverPendingSelection() else { return .unavailable }
        if let frontmost = NSWorkspace.shared.frontmostApplication, allows(frontmost) {
            prepare(frontmost)
        }
        failureReason = "Focused text field is unavailable"
        guard let target = focusedTarget(expectedPID: expectedPID) else { return .unavailable }
        prepare(target.application)

        let element = target.element
        failureReason = "Focused field is protected or unsupported"
        guard isSafe(element) else { return .unavailable }

        let classes = attribute("AXDOMClassList", of: element) as? [String] ?? []
        if classes.contains("native-edit-context") {
            let count = (attribute(kAXNumberOfCharactersAttribute, of: element) as? NSNumber)?
                .intValue ?? 0
            if count == 0 {
                failureReason = nil
                return .opaque(OpaqueTextTarget(element: element, processID: target.processID))
            }
        }

        guard let selection = selectedRange(of: element) else {
            failureReason = nil
            return .opaque(OpaqueTextTarget(element: element, processID: target.processID))
        }
        failureReason = "Focused field does not expose a collapsed caret"
        guard selection.location >= 0, selection.length == 0
        else { return .unavailable }

        let role = attribute(kAXRoleAttribute, of: element) as? String ?? ""
        let isWebEditor = isChromium(target.application) || isWebContent(element)
        let selectionMarkers: AXTextMarkerRange?
        let hasWritableCaret: Bool
        if isWebEditor {
            if let markers = selectedTextMarkers(of: element),
               isSettable("AXSelectedTextMarkerRange", on: element) {
                selectionMarkers = markers
                hasWritableCaret = true
            } else if role == kAXTextFieldRole,
                      isSettable(kAXSelectedTextRangeAttribute, on: element) {
                selectionMarkers = nil
                hasWritableCaret = true
            } else {
                selectionMarkers = nil
                hasWritableCaret = false
            }
        } else {
            selectionMarkers = nil
            hasWritableCaret = isSettable(kAXSelectedTextRangeAttribute, on: element)
        }
        failureReason = "Focused field does not expose a writable caret"
        guard hasWritableCaret else {
            failureReason = nil
            return .opaque(OpaqueTextTarget(element: element, processID: target.processID))
        }

        let characterCount = (attribute(kAXNumberOfCharactersAttribute, of: element) as? NSNumber)?
            .intValue ?? selection.location
        let start = max(0, selection.location - 1_024)
        let length = selection.location - start + min(128, max(0, characterCount - selection.location))
        let contextRange = NSRange(location: start, length: length)
        let prefixRange = NSRange(location: start, length: selection.location - start)
        failureReason = "Focused field does not expose readable text"
        // Chromium can report a character count larger than its addressable text.
        guard let text = string(in: contextRange, of: element)
            ?? string(in: prefixRange, of: element)
        else {
            failureReason = nil
            return .opaque(OpaqueTextTarget(element: element, processID: target.processID))
        }
        guard selectedRange(of: element) == selection else {
            failureReason = "Editor changed its caret while reading text"
            return .unavailable
        }

        failureReason = nil
        return .readable(TextSnapshot(
            element: element,
            processID: target.processID,
            selection: selection,
            selectionMarkers: selectionMarkers,
            contextStart: start,
            text: text
        ))
    }

    func recoverPendingSelection() -> Bool {
        guard !pendingSelections.isEmpty else { return true }
        pendingSelections.removeAll {
            NSRunningApplication(processIdentifier: $0.snapshot.processID)?.isTerminated != false
        }
        guard let currentTarget = focusedTarget() else {
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard let frontPID,
                  pendingSelections.contains(where: { $0.snapshot.processID == frontPID })
            else { return true }
            failureReason = "Felix could not restore its selection; move the caret before typing"
            return false
        }
        failureReason = "Felix could not restore its selection; move the caret before typing"
        let focused = currentTarget.element
        guard let index = pendingSelections.firstIndex(where: { CFEqual($0.snapshot.element, focused) })
        else { return true }
        let pending = pendingSelections[index]
        guard let current = selectedRange(of: focused) else { return false }
        if !pending.writeWasSubmitted {
            guard current == pending.originalRange || current == pending.snapshot.selection else {
                pendingSelections.remove(at: index)
                failureReason = nil
                return true
            }
            guard string(
                in: NSRange(
                    location: pending.snapshot.contextStart,
                    length: (pending.snapshot.text as NSString).length
                ), of: focused
            ) == pending.snapshot.text,
                  setSelection(
                    pending.snapshot.selection, markers: pending.snapshot.selectionMarkers, on: focused
                  ),
                  selectedRange(of: focused) == pending.snapshot.selection
            else { return false }
            pendingSelections.remove(at: index)
            failureReason = nil
            return true
        }
        let replacementIsVisible = pending.writeWasSubmitted && string(
            in: NSRange(
                location: pending.snapshot.contextStart,
                length: (pending.replacementContext as NSString).length
            ), of: focused
        ) == pending.replacementContext
        if !replacementIsVisible, current == pending.snapshot.selection,
           string(
            in: NSRange(
                location: pending.snapshot.contextStart, length: (pending.snapshot.text as NSString).length
            ), of: focused
           ) == pending.snapshot.text {
            return false
        }
        let needsCaretUpdate = current.length == 0 && replacementIsVisible
            && current.location != pending.caret
            && (current.location == pending.snapshot.selection.location
                || current.location == pending.originalRange.location)
        guard needsCaretUpdate || (current.length > 0
              && (current == pending.originalRange || current == pending.replacementRange))
        else {
            pendingSelections.remove(at: index)
            failureReason = nil
            return true
        }

        let location: Int
        if pending.writeWasSubmitted {
            guard replacementIsVisible else { return false }
            location = pending.caret
        } else {
            location = NSMaxRange(current)
        }
        let markers: AXTextMarkerRange?
        if pending.snapshot.selectionMarkers != nil {
            guard let selected = selectedTextMarkers(of: focused),
                  let caret = marker(
                    from: AXTextMarkerRangeCopyEndMarker(selected),
                    offset: location - NSMaxRange(current), of: focused
                  )
            else { return false }
            markers = AXTextMarkerRangeCreate(nil, caret, caret)
        } else {
            markers = nil
        }
        let collapsed = NSRange(location: location, length: 0)
        guard setSelection(collapsed, markers: markers, on: focused),
              selectedRange(of: focused) == collapsed
        else { return false }
        pendingSelections.remove(at: index)
        failureReason = nil
        return true
    }

    func selection(in expected: TextSnapshot) -> TextSelectionResult {
        failureReason = "Correction focus changed"
        guard isTargetApplicationAllowed(processID: expected.processID)
        else { return .changed }
        failureReason = "Editor caret is temporarily unavailable"
        guard let focused = focusedElement(expectedPID: expected.processID) else { return .unavailable }
        guard CFEqual(focused, expected.element) else {
            failureReason = "Correction focus changed"
            return .changed
        }
        guard let range = selectedRange(of: focused) else { return .unavailable }
        guard range.location >= 0, range.length == 0 else {
            failureReason = "Correction selection changed"
            return .changed
        }
        failureReason = nil
        return .caret(range.location)
    }

    func matchesOpaqueTarget(_ target: OpaqueTextTarget) -> Bool {
        failureReason = "Correction focus changed"
        guard let current = focusedTarget(expectedPID: target.processID),
              CFEqual(current.element, target.element),
              isSafe(current.element)
        else { return false }
        if let range = selectedRange(of: current.element), range.length > 0 {
            failureReason = "Correction selection changed"
            return false
        }
        failureReason = nil
        return true
    }

    func replaceOpaque(
        deleteCount: Int,
        replacement: String,
        in target: OpaqueTextTarget
    ) -> Bool {
        guard !replacementIsInFlight else {
            failureReason = "Previous replacement is still being confirmed"
            return false
        }
        replacementIsInFlight = true
        defer { replacementIsInFlight = false }
        guard deleteCount > 0, !IsSecureEventInputEnabled(),
              let current = focusedTarget(expectedPID: target.processID),
              CFEqual(current.element, target.element),
              isSafe(current.element)
        else {
            failureReason = "Text or focus changed before correction"
            return false
        }
        if let range = selectedRange(of: current.element), range.length > 0 {
            failureReason = "Focused field has an active selection"
            return false
        }
        guard let insertion = keyboardInsertion(replacement),
              let source = CGEventSource(stateID: .privateState)
        else { return false }

        var backspaces: [(CGEvent, CGEvent)] = []
        backspaces.reserveCapacity(deleteCount)
        for _ in 0..<deleteCount {
            guard let down = CGEvent(
                keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: true
            ), let up = CGEvent(
                keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: false
            ) else {
                failureReason = "Keyboard deletion event could not be created"
                return false
            }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: felixSyntheticEventTag)
            }
            backspaces.append((down, up))
        }

        guard !IsSecureEventInputEnabled() else {
            failureReason = "Secure input active - suspended"
            return false
        }
        for (down, up) in backspaces {
            down.postToPid(target.processID)
            up.postToPid(target.processID)
        }
        insertion.0.postToPid(target.processID)
        insertion.1.postToPid(target.processID)
        failureReason = nil
        return true
    }

    func replace(
        range: NSRange,
        original: String,
        replacement: String,
        in expected: TextSnapshot
    ) async -> TextReplacementResult {
        guard !replacementIsInFlight else {
            failureReason = "Previous replacement is still being confirmed"
            return .unchanged
        }
        replacementIsInFlight = true
        defer { replacementIsInFlight = false }
        guard recoverPendingSelection() else { return .unchanged }
        failureReason = "Correction range is outside the verified text"
        let context = expected.text as NSString
        let localRange = NSRange(
            location: range.location - expected.contextStart, length: range.length
        )
        guard localRange.location >= 0, range.length >= 0,
              NSMaxRange(localRange) <= context.length,
              NSMaxRange(range) <= expected.selection.location,
              expected.caretOffset <= context.length,
              context.substring(with: localRange) == original
        else { return .unchanged }

        let suffixRange = NSRange(
            location: NSMaxRange(localRange), length: expected.selection.location - NSMaxRange(range)
        )
        guard suffixRange.length <= 4 else { return .unchanged }
        let suffix = context.substring(with: suffixRange)
        guard suffix.unicodeScalars.allSatisfy({
                  CharacterSet.whitespaces.contains($0)
                      || CharacterSet(charactersIn: ".!?,;:\u{2026}").contains($0)
              })
        else { return .unchanged }

        let editRange = NSRange(location: range.location, length: range.length + suffixRange.length)
        let originalText = original + suffix
        let replacementText = replacement + suffix
        let replacementContext = context.replacingCharacters(
            in: NSRange(location: localRange.location, length: editRange.length), with: replacementText
        )
        let caretLocation = range.location + (replacementText as NSString).length
        failureReason = "Focused app is unavailable"
        guard !IsSecureEventInputEnabled(),
              let currentTarget = focusedTarget(expectedPID: expected.processID)
        else { return .unchanged }
        let application = currentTarget.application
        let focused = currentTarget.element

        failureReason = "Text or focus changed before correction"
        guard CFEqual(focused, expected.element), isSafe(focused)
        else { return .unchanged }

        let markers: AXTextMarkerRange?
        if expected.selectionMarkers != nil {
            failureReason = "Editor did not expose an exact replacement range"
            guard let caretMarkers = selectedTextMarkers(of: focused),
                  let start = marker(
                    before: AXTextMarkerRangeCopyEndMarker(caretMarkers),
                    count: editRange.length, of: focused
                  )
            else { return .unchanged }
            let range = AXTextMarkerRangeCreate(nil, start, AXTextMarkerRangeCopyEndMarker(caretMarkers))
            guard (parameterizedAttribute(
                "AXStringForTextMarkerRange", value: range, of: focused
            ) as? String) == originalText
            else { return .unchanged }
            markers = range
        } else {
            markers = nil
        }
        let isWebEditor = isChromium(application) || isWebContent(focused)
        let usesAtomicOperation = markers != nil
            && supportsAtomicReplacement(on: focused, in: application)
        let usesSelectedText = !isWebEditor && markers == nil
            && isSettable(kAXSelectedTextAttribute, on: focused)
        let insertion = usesAtomicOperation || usesSelectedText ? nil : keyboardInsertion(replacementText)
        guard usesAtomicOperation || usesSelectedText || insertion != nil else { return .unchanged }

        failureReason = "Text or focus changed before correction"
        guard !IsSecureEventInputEnabled(),
              let verified = focusedElement(expectedPID: expected.processID),
              CFEqual(verified, focused), selectedRange(of: verified) == expected.selection,
              string(
                in: NSRange(location: expected.contextStart, length: context.length), of: verified
              ) == expected.text
        else { return .unchanged }

        failureReason = "Editor did not confirm replacement; no additional edit was attempted"
        if usesAtomicOperation, let markers {
            let operation: [String: Any] = [
                "AXTextOperationType": "TextOperationReplacePreserveCase",
                "AXTextOperationMarkerRanges": [markers],
                "AXTextOperationReplacementString": replacementText,
                "AXTextOperationSmartReplace": false
            ]
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                focused, "AXTextOperation" as CFString, operation as CFDictionary, &result
            ) == .success else { return .unconfirmed }
            // WebKit replaces the range and then leaves that replacement selected.
            collapseReplacementSelection(replacementText, caret: caretLocation, on: focused)
        } else {
            pendingSelections.append(PendingSelection(
                snapshot: expected, originalRange: editRange,
                replacementRange: NSRange(
                    location: editRange.location, length: (replacementText as NSString).length
                ), replacementContext: replacementContext, caret: caretLocation
            ))
            guard setSelection(editRange, markers: markers, on: focused),
                  await waitUntil({
                    guard let target = self.focusedElement(expectedPID: expected.processID),
                          CFEqual(target, focused),
                          self.string(in: editRange, of: target) == originalText
                    else { return false }
                    // Confirm selection last so the write can follow without more accessibility reads.
                    return self.selectedRange(of: target) == editRange
                  })
            else {
                let reported = selectedRange(of: focused)
                    .map { "\($0.location):\($0.length)" } ?? "unavailable"
                let selectedLength = (attribute(kAXSelectedTextAttribute, of: focused) as? String)
                    .map { ($0 as NSString).length.description } ?? "unavailable"
                _ = recoverPendingSelection()
                failureReason = "Editor selection not confirmed: requested \(editRange.location):\(editRange.length), reported \(reported), selected length \(selectedLength)"
                return .unconfirmed
            }
            guard !Task.isCancelled, !IsSecureEventInputEnabled()
            else {
                _ = recoverPendingSelection()
                return .unconfirmed
            }
            if let index = pendingSelections.firstIndex(where: { CFEqual($0.snapshot.element, focused) }) {
                pendingSelections[index].writeWasSubmitted = true
            }
            if usesSelectedText {
                let result = AXUIElementSetAttributeValue(
                    focused, kAXSelectedTextAttribute as CFString, replacementText as CFString
                )
                guard result == .success else {
                    if [.attributeUnsupported, .notImplemented].contains(result),
                       let index = pendingSelections.firstIndex(where: { CFEqual($0.snapshot.element, focused) }) {
                        pendingSelections[index].writeWasSubmitted = false
                    }
                    _ = recoverPendingSelection()
                    return .unconfirmed
                }
            } else if let insertion {
                insertion.0.postToPid(expected.processID)
                insertion.1.postToPid(expected.processID)
            }
        }
        guard await waitUntil({
            if usesAtomicOperation {
                self.collapseReplacementSelection(replacementText, caret: caretLocation, on: focused)
            }
            return self.recoverPendingSelection()
                && self.matches(expected, text: replacementContext, caret: caretLocation)
        }) else {
            failureReason = "Editor did not confirm replacement text and caret"
            return .unconfirmed
        }

        let replacementLength = (replacement as NSString).length
        let replacementRange = NSRange(location: range.location, length: replacementLength)
        let updatedMarkers = expected.selectionMarkers == nil ? nil : selectedTextMarkers(of: focused)
        guard (expected.selectionMarkers == nil || updatedMarkers != nil),
              matches(expected, text: replacementContext, caret: caretLocation)
        else { return .unconfirmed }
        let updated = TextSnapshot(
            element: focused, processID: expected.processID,
            selection: NSRange(location: caretLocation, length: 0), selectionMarkers: updatedMarkers,
            contextStart: expected.contextStart, text: replacementContext
        )

        failureReason = nil
        return .applied(
            snapshot: updated,
            bounds: bounds(of: replacementRange, in: updated)
        )
    }

    private func collapseReplacementSelection(
        _ replacement: String, caret: Int, on element: AXUIElement
    ) {
        let collapsed = NSRange(location: caret, length: 0)
        if selectedRange(of: element) == collapsed { return }
        guard let selected = selectedTextMarkers(of: element),
              (parameterizedAttribute(
                "AXStringForTextMarkerRange", value: selected, of: element
              ) as? String) == replacement
        else { return }
        let end = AXTextMarkerRangeCopyEndMarker(selected)
        let markers = AXTextMarkerRangeCreate(nil, end, end)
        _ = setSelection(collapsed, markers: markers, on: element)
        guard selectedRange(of: element) != collapsed else { return }
        var requested = CFRange(location: caret, length: 0)
        guard let value = AXValueCreate(.cfRange, &requested) else { return }
        _ = AXUIElementSetAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, value
        )
    }

    private func setSelection(
        _ range: NSRange, markers: AXTextMarkerRange?, on element: AXUIElement
    ) -> Bool {
        if let markers {
            return AXUIElementSetAttributeValue(
                element, "AXSelectedTextMarkerRange" as CFString, markers
            ) == .success
        }
        var requested = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &requested) else { return false }
        return AXUIElementSetAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, value
        ) == .success
    }

    private func keyboardInsertion(_ text: String) -> (CGEvent, CGEvent)? {
        failureReason = "Keyboard insertion permission is unavailable"
        guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { return nil }
        let characters = Array(text.utf16)
        return characters.withUnsafeBufferPointer { buffer in
            guard let pointer = buffer.baseAddress else {
                failureReason = "Replacement text is empty"
                return nil
            }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: felixSyntheticEventTag)
                event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: pointer)
            }
            return (down, up)
        }
    }

    private func matches(_ snapshot: TextSnapshot, text: String, caret: Int) -> Bool {
        guard let focused = focusedElement(expectedPID: snapshot.processID),
              CFEqual(focused, snapshot.element),
              selectedRange(of: focused) == NSRange(location: caret, length: 0)
        else { return false }
        return string(
            in: NSRange(location: snapshot.contextStart, length: (text as NSString).length),
            of: focused
        ) == text
    }

    private func supportsAtomicReplacement(
        on element: AXUIElement, in application: NSRunningApplication
    ) -> Bool {
        // Older WebKit can interpret an unknown replacement operation as selection.
        if !isChromium(application), attribute("ChromeAXNodeId", of: element) == nil {
            guard #available(macOS 15.2, *) else { return false }
        }
        var attributes: CFArray?
        return AXUIElementCopyParameterizedAttributeNames(element, &attributes) == .success
            && (attributes as? [String] ?? []).contains("AXTextOperation")
    }

    private func bounds(of range: NSRange, in snapshot: TextSnapshot) -> CGRect? {
        guard let focused = focusedElement(expectedPID: snapshot.processID),
              CFEqual(focused, snapshot.element)
        else { return nil }
        var requested = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &requested) else { return nil }
        if let rectangle = bounds(
            for: kAXBoundsForRangeParameterizedAttribute, value: rangeValue, of: focused
        ) {
            return rectangle
        }

        // Chromium can expose text-marker geometry even when numeric bounds are empty.
        // Numeric paragraph-end offsets can include the next paragraph in Chromium.
        let suffixLength = snapshot.selection.location - NSMaxRange(range)
        guard range.length > 0, (0...4).contains(suffixLength),
              selectedRange(of: focused) == snapshot.selection,
              let selectedMarkers = selectedTextMarkers(of: focused),
              let expectedText = string(in: range, of: focused)
        else { return nil }
        let caretMarker = AXTextMarkerRangeCopyEndMarker(selectedMarkers)
        guard let end = marker(before: caretMarker, count: suffixLength, of: focused),
              let start = marker(before: end, count: range.length, of: focused)
        else { return nil }
        let markers = AXTextMarkerRangeCreate(nil, start, end)
        guard (parameterizedAttribute(
            "AXStringForTextMarkerRange", value: markers, of: focused
        ) as? String) == expectedText
        else { return nil }
        return bounds(for: "AXBoundsForTextMarkerRange", value: markers, of: focused)
    }

    func bounds(ofWord word: String, typed: String, in element: AXUIElement) async -> CGRect? {
        let normalizedTyped = typed.replacingOccurrences(of: "\u{00A0}", with: " ")
        let deadline = ProcessInfo.processInfo.systemUptime + 0.12
        repeat {
            if let rect = visibleBounds(ofWord: word, typed: normalizedTyped, in: element) {
                return rect
            }
            do {
                try await Task.sleep(for: .milliseconds(8))
            } catch { return nil }
        } while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }

    private func visibleBounds(ofWord word: String, typed: String, in root: AXUIElement) -> CGRect? {
        guard (word as NSString).length > 0 else { return nil }
        var best: (rect: CGRect, width: CGFloat)?
        var remaining = 500
        func visit(_ element: AXUIElement, depth: Int) {
            guard remaining > 0, depth < 14 else { return }
            remaining -= 1
            if let value = attribute(kAXValueAttribute, of: element) as? String,
               let frame = elementFrame(element),
               let wordRange = trailingWordRange(word, in: value),
               sharesTypedSuffix(value, typed: typed) {
                let sourceLength = (value as NSString).length
                if sourceLength > 0, frame.width >= 4, (4..<80).contains(frame.height) {
                    let start = frame.minX + frame.width * CGFloat(wordRange.location) / CGFloat(sourceLength)
                    let width = max(frame.width * CGFloat(wordRange.length) / CGFloat(sourceLength), 4)
                    let rect = CGRect(
                        x: start, y: frame.minY,
                        width: min(width, frame.maxX - start), height: frame.height
                    )
                    if best == nil || frame.width <= best!.width {
                        best = (rect, frame.width)
                    }
                }
            }
            guard let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] else { return }
            for child in children.prefix(80) {
                visit(child, depth: depth + 1)
                if remaining == 0 { return }
            }
        }
        visit(root, depth: 0)
        return best?.rect
    }

    private func sharesTypedSuffix(_ value: String, typed: String) -> Bool {
        let line = value.replacingOccurrences(of: "\u{00A0}", with: " ")
        guard !line.isEmpty, !typed.isEmpty else { return false }
        return typed.hasSuffix(line) || line.hasSuffix(typed)
    }

    private func trailingWordRange(_ word: String, in value: String) -> NSRange? {
        let source = value.replacingOccurrences(of: "\u{00A0}", with: " ") as NSString
        let wordLength = (word as NSString).length
        guard wordLength > 0, source.length >= wordLength else { return nil }
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".!?,;:\u{2026}"))
        var end = source.length
        var removed = 0
        while end > 0, removed < 4 {
            let character = source.substring(with: NSRange(location: end - 1, length: 1))
            guard character.unicodeScalars.allSatisfy({ separators.contains($0) }) else { break }
            end -= 1
            removed += 1
        }
        guard end >= wordLength else { return nil }
        let start = end - wordLength
        guard source.substring(with: NSRange(location: start, length: wordLength)) == word else { return nil }
        if start > 0 {
            let previous = source.substring(with: NSRange(location: start - 1, length: 1))
            guard previous.unicodeScalars.allSatisfy({ !Character($0).isLetter }) else { return nil }
        }
        return NSRange(location: start, length: wordLength)
    }

    private func elementFrame(_ element: AXUIElement) -> CGRect? {
        if let value = attribute("AXFrame", of: element), CFGetTypeID(value) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(value as! AXValue, .cgRect, &rect),
               !rect.isNull, !rect.isInfinite, !rect.isEmpty,
               rect.width < 4_000, rect.height < 400 {
                return rect
            }
        }
        guard let positionValue = attribute(kAXPositionAttribute, of: element),
              let sizeValue = attribute(kAXSizeAttribute, of: element),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0, size.width < 4_000, size.height < 400
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func marker(before marker: AXTextMarker, count: Int, of element: AXUIElement) -> AXTextMarker? {
        self.marker(from: marker, offset: -count, of: element)
    }

    private func marker(from marker: AXTextMarker, offset: Int, of element: AXUIElement) -> AXTextMarker? {
        var current = marker
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        let attribute = offset < 0 ? "AXPreviousTextMarkerForTextMarker" : "AXNextTextMarkerForTextMarker"
        for _ in 0..<abs(offset) {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                failureReason = "Editor did not provide the text-marker range promptly"
                return nil
            }
            guard let previous = parameterizedAttribute(
                attribute, value: current, of: element
            ), CFGetTypeID(previous) == AXTextMarkerGetTypeID()
            else { return nil }
            current = previous as! AXTextMarker
        }
        return current
    }

    private func bounds(
        for parameter: String, value: CFTypeRef, of element: AXUIElement
    ) -> CGRect? {
        guard let result = parameterizedAttribute(parameter, value: value, of: element),
              CFGetTypeID(result) == AXValueGetTypeID()
        else { return nil }
        var rectangle = CGRect.zero
        guard AXValueGetValue(result as! AXValue, .cgRect, &rectangle),
              !rectangle.isNull, !rectangle.isInfinite, !rectangle.isEmpty
        else { return nil }
        return rectangle
    }

    func prepare(_ application: NSRunningApplication, force: Bool = false) {
        guard hasAccessibilityAccess else { return }
        preparedProcesses = preparedProcesses.filter {
            NSRunningApplication(processIdentifier: $0)?.isTerminated == false
        }
        let pid = application.processIdentifier
        if !force, preparedProcesses.contains(pid) { return }

        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.04)
        guard isChromium(application) || isSettable("AXManualAccessibility", on: element)
        else { return }
        if (attribute("AXManualAccessibility", of: element) as? Bool) == true {
            preparedProcesses.insert(pid)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        // Electron restarts its two-second activation delay on every accessibility request.
        if let requestedAt = accessibilityRequests[pid],
           now - requestedAt < 3 {
            return
        }
        accessibilityRequests[pid] = now
        let result = AXUIElementSetAttributeValue(
            element, "AXManualAccessibility" as CFString, kCFBooleanTrue
        )
        if result == .success {
            preparedProcesses.insert(pid)
        } else if result != .attributeUnsupported {
            accessibilityLog.error("Unable to enable browser accessibility: \(result.rawValue)")
        }
    }

    private func isChromium(_ application: NSRunningApplication?) -> Bool {
        let identifier = application?.bundleIdentifier?.lowercased() ?? ""
        return [
            "com.google.chrome", "com.microsoft.edgemac", "com.brave.browser",
            "company.thebrowser.browser", "com.operasoftware.opera", "com.vivaldi.vivaldi",
            "com.microsoft.vscode", "com.deanmsmith.notas.electron", "com.tinyspeck.slackmacgap"
        ].contains(where: identifier.hasPrefix)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        repeat {
            guard !Task.isCancelled, !IsSecureEventInputEnabled() else { return false }
            if condition() { return true }
            do {
                try await Task.sleep(for: .milliseconds(4))
            } catch { return false }
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    private func isTargetApplicationAllowed(processID: pid_t) -> Bool {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier == processID {
            return frontmost.map(allows) == true
        }
        guard let owner = NSRunningApplication(processIdentifier: processID),
              !owner.isTerminated
        else { return false }
        if owner.activationPolicy == .prohibited {
            return frontmost.map(allows) == true
        }
        return owner.activationPolicy == .accessory && allows(owner)
    }

    private func focusedTarget(
        expectedPID: pid_t? = nil
    ) -> (element: AXUIElement, application: NSRunningApplication, processID: pid_t)? {
        guard !IsSecureEventInputEnabled(), hasAccessibilityAccess else { return nil }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let appElement = frontmost.map { app -> AXUIElement in
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.04)
            return element
        }
        guard let value = attribute(kAXFocusedUIElementAttribute, of: systemWide)
            ?? appElement.flatMap({ attribute(kAXFocusedUIElementAttribute, of: $0) }),
              CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }

        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.04)
        var processID: pid_t = 0
        guard AXUIElementGetPid(element, &processID) == .success,
              let owner = NSRunningApplication(processIdentifier: processID),
              !owner.isTerminated
        else { return nil }
        if let expectedPID, processID != expectedPID {
            guard frontmost?.processIdentifier == expectedPID,
                  owner.activationPolicy == .prohibited
            else { return nil }
        }
        guard isTargetApplicationAllowed(processID: processID) else { return nil }
        let application = owner.activationPolicy == .prohibited ? (frontmost ?? owner) : owner
        return (element, application, processID)
    }

    private func focusedElement(expectedPID: pid_t) -> AXUIElement? {
        focusedTarget(expectedPID: expectedPID)?.element
    }

    private func isSafe(_ element: AXUIElement) -> Bool {
        guard let role = attribute(kAXRoleAttribute, of: element) as? String,
              isEditable(element, role: role),
              (attribute(kAXEnabledAttribute, of: element) as? Bool) != false,
              (attribute("AXReadOnly", of: element) as? Bool) != true,
              (attribute("AXProtectedContent", of: element) as? Bool) != true
        else { return false }

        let subrole = (attribute(kAXSubroleAttribute, of: element) as? String ?? "").lowercased()
        guard !subrole.contains("secure") else { return false }

        let usesFullFieldMetadata = role == kAXTextFieldRole || role == kAXComboBoxRole
        let names = usesFullFieldMetadata
            ? [
                kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute,
                kAXRoleDescriptionAttribute, "AXPlaceholderValue", "AXDOMIdentifier",
                "AXAutocompleteValue"
            ]
            : ["AXPlaceholderValue", "AXAutocompleteValue"]
        let descriptions = names.compactMap { attribute($0, of: element) as? String }
        let classes = usesFullFieldMetadata
            ? (attribute("AXDOMClassList", of: element) as? [String] ?? [])
            : []
        let hints = (descriptions + classes).map { String($0.prefix(512)) }
            .joined(separator: " ").lowercased()
        return ![
            "password", "passwd", "passphrase", "one-time", "verification code",
            "credit card", "card number", "cc-number", "cc-csc", "security code",
            "api key", "secret key"
        ].contains(where: hints.contains)
    }

    private func isEditable(_ element: AXUIElement, role: String) -> Bool {
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXLayoutArea"].contains(role) {
            return true
        }
        if attribute("AXEditableAncestor", of: element) != nil
            || isSettable(kAXSelectedTextAttribute, on: element) {
            return true
        }
        return ["AXWebArea", "AXDocument", kAXGroupRole].contains(role)
            && isSettable(kAXValueAttribute, on: element)
    }

    private func isWebContent(_ element: AXUIElement) -> Bool {
        if attribute("AXDOMClassList", of: element) != nil { return true }
        var current = element
        for _ in 0..<64 {
            if attribute(kAXRoleAttribute, of: current) as? String == "AXWebArea" { return true }
            guard let parent = attribute(kAXParentAttribute, of: current),
                  CFGetTypeID(parent) == AXUIElementGetTypeID()
            else { return false }
            current = parent as! AXUIElement
        }
        return false
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
        else { return nil }
        return value
    }

    private func parameterizedAttribute(_ name: String, value: CFTypeRef, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, name as CFString, value, &result
        ) == .success
        else { return nil }
        return result
    }

    private func selectedRange(of element: AXUIElement) -> NSRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func isSettable(_ name: String, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success
            && settable.boolValue
    }

    private func selectedTextMarkers(of element: AXUIElement) -> AXTextMarkerRange? {
        guard let value = attribute("AXSelectedTextMarkerRange", of: element),
              CFGetTypeID(value) == AXTextMarkerRangeGetTypeID()
        else { return nil }
        return (value as! AXTextMarkerRange)
    }

    private func string(in range: NSRange, of element: AXUIElement) -> String? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        var requested = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &requested) else { return nil }
        var value: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value
        )
        if [.parameterizedAttributeUnsupported, .attributeUnsupported, .notImplemented].contains(result) {
            return valueString(in: range, of: element)
        }
        guard result == .success,
              let text = value as? String, (text as NSString).length == range.length
        else { return nil }
        return text
    }

    private func valueString(in range: NSRange, of element: AXUIElement) -> String? {
        if let count = attribute(kAXNumberOfCharactersAttribute, of: element) as? NSNumber,
           !(0...16_384).contains(count.intValue) {
            return nil
        }
        guard range.location >= 0, range.length >= 0,
              let text = attribute(kAXValueAttribute, of: element) as? String
        else { return nil }
        let source = text as NSString
        guard source.length <= 16_384, range.location <= source.length,
              range.length <= source.length - range.location
        else { return nil }
        return source.substring(with: range)
    }
}