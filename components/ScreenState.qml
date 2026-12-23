import Quickshell
import qs.services

PersistentProperties {
    required property ShellScreen modelData

    // Drawer visibilities
    property bool bar
    // A temporary edge reveal overlays apps. Only pinning reserves desktop space.
    property bool barOverlay
    onBarChanged: {
        if (!bar)
            barOverlay = false;
    }
    property bool osd
    property bool osdExpanded
    // Quick notes (modules/notes)
    property bool notes
    property bool session
    // The power menu is the bar's popout on this screen (it has a power button)
    property bool sessionAtBar
    property bool launcher
    // The launcher opened at its clipboard page
    property bool launcherClips
    onLauncherChanged: {
        if (!launcher)
            launcherClips = false;
    }
    property bool dashboard
    property bool utilities
    // The page the island shows while it's open
    property string islandPage
    property bool sidebar
    // Brought out by touch (a swipe in from an edge, a tap on the bar): a finger can't hover, so
    // it stays until a tap outside it (ContentWindow's focus grab) or the same swipe again
    property bool touchOpened
    onTouchOpenedChanged: if (touchOpened) ShellState.setAutoTouchMode(true)
    // A finger pulled the dashboard only as far as its pill and let go: the pill stays out (a
    // finger can't hover it) until a tap outside, a tap on it, or a pull up
    property bool touchPeek

    // Dashboard state
    property int dashboardTab
    // Opened at one page from the island's buttons: that page alone, no tabs
    property bool dashboardSolo
    // The island shows a page to work in (the settings): it stays open when the pointer leaves,
    // takes the keyboard, and closes on Escape or a click outside
    property bool dashboardSticky
    // A page of the island asked for (e.g. "settings" from the quick settings' lists), and the
    // settings page to show there (a page id, PageRegistry)
    property string dashboardRequest
    property string dashboardSettingsPage
    property string dashboardQuickDetail
    property date dashboardDate: new Date()
}
