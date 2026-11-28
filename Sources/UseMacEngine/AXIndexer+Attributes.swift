import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

extension AXIndexer {
    // MARK: - Batched AX Attribute Helpers

    private static func isAXErrorSentinel(_ obj: AnyObject) -> Bool {
        if obj is NSNull { return true }
        guard CFGetTypeID(obj) == AXValueGetTypeID() else { return false }
        let axVal = unsafeBitCast(obj, to: AXValue.self)
        return AXValueGetType(axVal) == .axError
    }

    private static func stringFromAX(_ obj: AnyObject?) -> String? {
        guard let obj, !isAXErrorSentinel(obj) else { return nil }
        return obj as? String
    }

    private static func valueStringFromAX(_ obj: AnyObject?) -> String? {
        guard let obj, !isAXErrorSentinel(obj) else { return nil }
        if let str = obj as? String { return str }
        if let num = obj as? NSNumber { return num.stringValue }
        return nil
    }

    private static func boolFromAX(_ obj: AnyObject?) -> Bool? {
        guard let obj, !isAXErrorSentinel(obj) else { return nil }
        return (obj as? NSNumber)?.boolValue
    }

    private static func frameFromAX(posObj: AnyObject?, sizeObj: AnyObject?) -> ScreenRect? {
        guard let posObj, let sizeObj,
              !isAXErrorSentinel(posObj), !isAXErrorSentinel(sizeObj),
              CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }
        let posVal = unsafeBitCast(posObj, to: AXValue.self)
        let sizeVal = unsafeBitCast(sizeObj, to: AXValue.self)
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &point),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }
        return ScreenRect(
            x: Double(point.x),
            y: Double(point.y),
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    private static func elementArrayFromAX(_ obj: AnyObject?) -> [AXUIElement]? {
        guard let obj, !isAXErrorSentinel(obj), let array = obj as? [AnyObject] else { return nil }
        var result: [AXUIElement] = []
        result.reserveCapacity(array.count)
        for item in array where CFGetTypeID(item) == AXUIElementGetTypeID() {
            result.append(unsafeBitCast(item, to: AXUIElement.self))
        }
        return result
    }

    /// Fetches all node attributes in 1 Mach IPC via `AXUIElementCopyMultipleAttributeValues`,
    /// falling back to single-attribute reads if the batched API fails.
    func copyBatchedAttributes(
        _ element: AXUIElement,
        includeChildren: Bool,
        includeVisibleChildren: Bool
    ) -> BatchedNodeAttributes? {
        let attrList: CFArray
        let expectedCount: Int
        if includeChildren {
            if includeVisibleChildren {
                attrList = Self.traverseAttributesWithVisible
                expectedCount = 10
            } else {
                attrList = Self.traverseAttributesAll
                expectedCount = 9
            }
        } else {
            attrList = Self.nodeOnlyAttributes
            expectedCount = 8
        }

        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            attrList,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesRef
        )

        if err == .success, let values = valuesRef as? [AnyObject], values.count >= expectedCount {
            guard let role = Self.stringFromAX(values[0]) else {
                return nil
            }
            return BatchedNodeAttributes(
                role: role,
                title: Self.stringFromAX(values[1]),
                description: Self.stringFromAX(values[2]),
                fullValue: Self.valueStringFromAX(values[3]),
                frame: Self.frameFromAX(posObj: values[4], sizeObj: values[5]),
                focused: Self.boolFromAX(values[6]),
                enabled: Self.boolFromAX(values[7]),
                children: includeChildren ? Self.elementArrayFromAX(values[8]) : nil,
                visibleChildren: (includeChildren && includeVisibleChildren) ? Self.elementArrayFromAX(values[9]) : nil
            )
        }

        // Single-attribute fallback if batched call returned `.apiDisabled` or another error.
        guard let role = copyStringAttribute(element, attribute: kAXRoleAttribute) else {
            return nil
        }
        return BatchedNodeAttributes(
            role: role,
            title: copyStringAttribute(element, attribute: kAXTitleAttribute),
            description: copyStringAttribute(element, attribute: kAXDescriptionAttribute),
            fullValue: copyFullValue(element),
            frame: copyFrame(element),
            focused: copyBoolAttribute(element, attribute: kAXFocusedAttribute),
            enabled: copyBoolAttribute(element, attribute: kAXEnabledAttribute),
            children: includeChildren ? copyElementArrayAttribute(element, attribute: kAXChildrenAttribute) : nil,
            visibleChildren: (includeChildren && includeVisibleChildren)
                ? copyElementArrayAttribute(element, attribute: kAXVisibleChildrenAttribute)
                : nil
        )
    }

    func copyRoleAndChildren(_ element: AXUIElement) -> (role: String, children: [AXUIElement])? {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.roleAndChildrenAttributes,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesRef
        )
        guard err == .success, let values = valuesRef as? [AnyObject], values.count >= 2 else {
            return nil
        }
        let role = Self.stringFromAX(values[0]) ?? "AXUnknown"
        let children = Self.elementArrayFromAX(values[1]) ?? []
        return (role, children)
    }

    private func copyAttribute(_ element: AXUIElement, attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        guard let ref = copyAttribute(element, attribute: attribute) else { return nil }
        return ref as? String
    }

    func copyFullValue(_ element: AXUIElement) -> String? {
        guard let ref = copyAttribute(element, attribute: kAXValueAttribute) else { return nil }
        if let str = ref as? String { return str }
        if let num = ref as? NSNumber { return num.stringValue }
        return nil
    }

    private func copyBoolAttribute(_ element: AXUIElement, attribute: String) -> Bool? {
        guard let ref = copyAttribute(element, attribute: attribute) else { return nil }
        if let num = ref as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        guard let ref = copyAttribute(element, attribute: attribute) else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    func copyElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement]? {
        guard let ref = copyAttribute(element, attribute: attribute) else { return nil }
        guard let array = ref as? [AnyObject] else { return nil }
        var result: [AXUIElement] = []
        result.reserveCapacity(array.count)
        for item in array {
            if CFGetTypeID(item) == AXUIElementGetTypeID() {
                result.append(unsafeBitCast(item, to: AXUIElement.self))
            }
        }
        return result
    }

    func copyFrame(_ element: AXUIElement) -> ScreenRect? {
        guard let posRef = copyAttribute(element, attribute: kAXPositionAttribute),
              let sizeRef = copyAttribute(element, attribute: kAXSizeAttribute),
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }

        let posVal = unsafeBitCast(posRef, to: AXValue.self)
        let sizeVal = unsafeBitCast(sizeRef, to: AXValue.self)

        var point = CGPoint.zero
        var size = CGSize.zero

        guard AXValueGetValue(posVal, .cgPoint, &point),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }

        return ScreenRect(
            x: Double(point.x),
            y: Double(point.y),
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    func copyActionNames(_ element: AXUIElement) -> [String] {
        var namesRef: CFArray?
        let err = AXUIElementCopyActionNames(element, &namesRef)
        guard err == .success, let names = namesRef as? [String] else {
            return []
        }
        return names
    }
}
