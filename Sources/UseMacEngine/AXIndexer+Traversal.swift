import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

extension AXIndexer {
    func traverse(element: AXUIElement, depth: Int, rawDepth: Int, context: inout TraversalContext) {
        let maxRawDepth = max(context.maxDepth * 4, 80)
        guard depth <= context.maxDepth, rawDepth <= maxRawDepth, context.visibleCount < context.maxElements else {
            return
        }
        guard !context.visited.contains(element) else {
            return
        }
        context.visited.insert(element)

        guard let attrs = copyBatchedAttributes(
            element,
            includeChildren: true,
            includeVisibleChildren: !context.includeOffscreen
        ) else {
            return
        }

        let role = attrs.role
        let title = attrs.nonEmptyTitle
        let value = attrs.clippedValue
        let frame = attrs.frame
        let offscreen = Self.isOffscreen(frame: frame, viewport: context.viewport)
        let isFlattenRole = Self.flattenRoles.contains(role)

        // Skip action IPC for offscreen non-flatten nodes when includeOffscreen == false.
        let needActions = isFlattenRole || !offscreen || context.includeOffscreen
        let actions = needActions ? copyActionNames(element) : []

        let isEmptyLayoutContainer = isFlattenRole
            && (title == nil || title?.isEmpty == true)
            && (value == nil || value?.isEmpty == true)
            && !actions.contains("AXPress")

        if !isEmptyLayoutContainer {
            if offscreen && !context.includeOffscreen {
                context.skippedOffscreenCount += 1
            } else {
                let meaningful = title != nil || value != nil
                    || Self.interactiveRoles.contains(role)
                    || !Self.interactiveActions.isDisjoint(with: actions)
                let include = offscreen
                    ? (context.includeOffscreen && meaningful && context.offscreenCount < context.maxOffscreen)
                    : true
                if include {
                    let id = stableId(for: element, in: context.key)
                    let node = makeNode(
                        id: id,
                        element: element,
                        attrs: attrs,
                        actions: actions,
                        focusedElement: context.focusedElement,
                        viewport: context.viewport
                    )
                    context.elements.append(node)
                    context.elementMap[id] = element
                    if offscreen {
                        context.offscreenCount += 1
                    } else {
                        context.visibleCount += 1
                    }
                    if node.focused && (context.focusedElementId == nil || role != "AXWindow") {
                        context.focusedElementId = id
                    }
                } else if offscreen && meaningful {
                    context.skippedOffscreenCount += 1
                }
            }
        }

        // Do NOT increment logical depth when stepping through flattenRoles containers.
        let nextDepth = isFlattenRole ? depth : depth + 1
        guard nextDepth <= context.maxDepth, rawDepth < maxRawDepth, context.visibleCount < context.maxElements else {
            return
        }

        let children: [AXUIElement]
        if !context.includeOffscreen && Self.visibleChildrenRoles.contains(role) {
            if let visible = attrs.visibleChildren, !visible.isEmpty {
                children = visible
                if let all = attrs.children, all.count > visible.count {
                    context.skippedOffscreenCount += (all.count - visible.count)
                }
            } else if (role == "AXTable" || role == "AXOutline"),
                      let visibleRows = copyElementArrayAttribute(element, attribute: kAXVisibleRowsAttribute),
                      !visibleRows.isEmpty {
                children = visibleRows
                if let all = attrs.children, all.count > visibleRows.count {
                    context.skippedOffscreenCount += (all.count - visibleRows.count)
                }
            } else {
                children = attrs.children ?? []
            }
        } else {
            children = attrs.children ?? []
        }

        let descendantsStart = context.elements.count
        for child in children {
            traverse(element: child, depth: nextDepth, rawDepth: rawDepth + 1, context: &context)
            if context.visibleCount >= context.maxElements {
                break
            }
        }
        if ScrollFallback.containerRoles.contains(role) {
            // Recorded even when the container itself is flattened out of the list (an unlabeled scroll area).
            context.scrollContainers.append(ScrollContainer(
                role: role,
                frame: frame,
                descendants: descendantsStart..<context.elements.count,
                depth: depth
            ))
        }
    }

    /// Chrome clips AX bounds to the visible viewport, so elements scrolled out of a list or page come back
    /// with no frame or a zero size; elements outside the window are offscreen too.
    static func isOffscreen(frame: ScreenRect?, viewport: ScreenRect?) -> Bool {
        guard let frame, frame.width >= 2, frame.height >= 2 else {
            return true
        }
        guard let viewport else {
            return false
        }
        let a = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
        let b = CGRect(x: viewport.x, y: viewport.y, width: viewport.width, height: viewport.height)
        return !a.intersects(b)
    }

    func makeNode(
        id: String,
        element: AXUIElement,
        attrs: BatchedNodeAttributes,
        actions: [String],
        focusedElement: AXUIElement?,
        viewport: ScreenRect?
    ) -> ElementNode {
        let isFocusedAttr = attrs.focused ?? false
        let isFocusedRef = focusedElement.map { CFEqual(element, $0) } ?? false
        let offscreen = Self.isOffscreen(frame: attrs.frame, viewport: viewport)
        let roleDescription: String? = {
            // Preserve labels for untitled native buttons such as macOS traffic-light close/minimize/zoom controls.
            guard attrs.nonEmptyTitle == nil, attrs.role == "AXButton" else { return nil }
            guard let raw = copyStringAttribute(element, attribute: kAXRoleDescriptionAttribute)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }()
        return ElementNode(
            id: id,
            role: attrs.role,
            title: attrs.nonEmptyTitle,
            value: attrs.clippedValue,
            roleDescription: roleDescription,
            enabled: attrs.enabled ?? true,
            focused: isFocusedAttr || isFocusedRef,
            frame: attrs.frame ?? ScreenRect(x: 0, y: 0, width: 0, height: 0),
            actions: actions,
            offscreen: offscreen ? true : nil
        )
    }
}
