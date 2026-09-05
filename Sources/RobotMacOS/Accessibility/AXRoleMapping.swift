import ApplicationServices
import Foundation
import RobotKit

/// Translation between macOS `AXRole` strings and the robot's normalized `ElementRole`.
///
/// This is the seam that keeps raw accessibility vocabulary out of the rest of the system, which
/// the spec calls for explicitly. Unmapped roles become `.other(raw)` rather than `.unknown`, so
/// no information is destroyed and an app with custom roles stays addressable.
public enum AXRoleMapping {

    public static func role(for rawRole: String, subrole: String?) -> ElementRole {
        // Subroles come first: they are more specific, and two of them change the *kind* of
        // element rather than merely describing it. A secure text field must never be treated
        // as an ordinary text field, and a window with the dialog subrole is a modal.
        if let subrole {
            switch subrole {
            case kAXSecureTextFieldSubrole: return .secureTextField
            case kAXSearchFieldSubrole: return .textField
            case kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole,
                 kAXToolbarButtonSubrole, kAXFullScreenButtonSubrole:
                return .toolbarButton
            case kAXDialogSubrole, kAXSystemDialogSubrole: return .dialog
            case kAXStandardWindowSubrole, kAXFloatingWindowSubrole: return .window
            case kAXOutlineRowSubrole: return .row
            case "AXTabButton": return .tab
            case kAXContentListSubrole, kAXDescriptionListSubrole, kAXDefinitionListSubrole:
                return .list
            case kAXSwitchSubrole, kAXToggleSubrole: return .checkBox
            case kAXTableRowSubrole: return .row
            case kAXSortButtonSubrole: return .button
            default: break
            }
            if subrole == "AXHeading" { return .heading }
        }

        switch rawRole {
        case kAXApplicationRole: return .application
        case kAXWindowRole: return .window
        case kAXSheetRole: return .sheet
        case kAXDrawerRole: return .drawer
        case kAXPopoverRole: return .popover
        case kAXButtonRole: return .button
        case kAXPopUpButtonRole: return .popUpButton
        case kAXMenuButtonRole: return .menuButton
        case kAXCheckBoxRole: return .checkBox
        case kAXRadioButtonRole: return .radioButton
        case kAXRadioGroupRole: return .radioGroup
        case kAXDisclosureTriangleRole: return .disclosureTriangle
        case kAXSliderRole: return .slider
        case kAXIncrementorRole: return .stepper
        case kAXTextFieldRole: return .textField
        case kAXTextAreaRole: return .textArea
        case kAXStaticTextRole: return .staticText
        case "AXLink": return .link
        case kAXImageRole: return .image
        case kAXMenuRole: return .menu
        case kAXMenuItemRole: return .menuItem
        case kAXMenuBarRole: return .menuBar
        case kAXMenuBarItemRole: return .menuBarItem
        case kAXListRole: return .list
        case kAXTableRole: return .table
        case kAXOutlineRole: return .outline
        case kAXRowRole: return .row
        case kAXColumnRole: return .column
        case kAXCellRole: return .cell
        case kAXTabGroupRole: return .tabGroup
        case kAXToolbarRole: return .toolbar
        case kAXGroupRole: return .group
        case kAXSplitGroupRole: return .splitGroup
        case kAXSplitterRole: return .splitter
        case kAXScrollAreaRole: return .scrollArea
        case kAXScrollBarRole: return .scrollBar
        case kAXProgressIndicatorRole: return .progressIndicator
        case kAXBusyIndicatorRole: return .busyIndicator
        case kAXComboBoxRole: return .comboBox
        case kAXHeadingRole: return .heading
        case kAXDateFieldRole, kAXTimeFieldRole: return .textField
        case kAXGridRole: return .table
        case kAXBrowserRole: return .outline
        case kAXUnknownRole: return .unknown
        case "AXWebArea": return .webArea
        default: return .other(rawRole)
        }
    }

    /// Map an `AXAction` name onto the robot's normalized action kinds.
    public static func actionKind(for name: String) -> ElementAction.Kind {
        switch name {
        case kAXPressAction: return .press
        case kAXIncrementAction: return .increment
        case kAXDecrementAction: return .decrement
        case kAXConfirmAction: return .confirm
        case kAXCancelAction: return .cancel
        case kAXShowMenuAction: return .showMenu
        case kAXPickAction: return .pick
        case kAXRaiseAction: return .raise
        case "AXScrollToVisible": return .scrollToVisible
        default: return .other
        }
    }

    /// Roles whose children are almost never worth walking.
    ///
    /// A menu bar's full subtree is every menu item in the application — thousands of nodes for
    /// an app like Xcode, none of which are on screen. Walking into these by default would make
    /// every observation an order of magnitude more expensive for no gain; the menu adapter
    /// walks them deliberately when a menu action is actually wanted.
    public static func shouldSkipChildren(of role: ElementRole, rawRole: String) -> Bool {
        switch role {
        case .menuBar, .menu:
            return true
        default:
            return false
        }
    }
}
