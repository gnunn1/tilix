/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.sidebar;

import std.algorithm;
import std.conv;
import std.datetime.stopwatch;
import std.experimental.logger;
import std.format;
import std.math : abs;
import std.range : zip;

import cairo.Context;
import cairo.Surface;

import gdk.Atom;
import gdk.DragContext;
import gdk.Event;
import gdk.Keysyms;
import gdk.Screen;
import gdk.Window: GdkWindow = Window;

import gio.Settings : GSettings = Settings;

import glib.c.functions : g_source_remove;

import gobject.Signals;

import gtk.Adjustment;
import gtk.Box;
import gtk.Button;
import gtk.DragAndDrop;
import gtk.EventBox;
import gtk.Image;
import gtk.Label;
import gtk.ListBox;
import gtk.ListBoxRow;
import gtk.Overlay;
import gtk.Revealer;
import gtk.ScrolledWindow;
import gtk.SelectionData;
import gtk.TargetEntry;
import gtk.Widget;

import gx.gtk.cairo;
import gx.gtk.util;

import gx.i18n.l10n;

static import gx.util.array;
import gx.gtk.threads;

import gx.tilix.common;
import gx.tilix.preferences;
import gx.tilix.session;

/**
 * Provides the session selecting sidebar
 *
 * Opening the sidebar has to be instant regardless of the number of sessions, so none of the thumbnails are
 * drawn while opening it. Rows and their thumbnails are kept while the sidebar is closed, what is shown
 * initially is the thumbnail from the last time. The ones that are outdated are then redrawn in small steps
 * which leaves the application responsive while this happens, see queueRefresh.
 */
class SideBar : Revealer {
private:

    // mixin for managing is action allowed event delegates
    mixin IsActionAllowedHandler;

    GSettings gsSettings;

    ListBox lbSessions;
    ScrolledWindow sw;

    bool blockSelectedHandler;

    /// Size of the thumbnails relative to the size of the window
    enum THUMBNAIL_FACTOR = 0.20;
    enum MIN_THUMBNAIL_WIDTH = 200;
    enum MAX_THUMBNAIL_WIDTH = 320;
    /// Approximate vertical space needed by a row in addition to the thumbnail
    enum ROW_EXTRA_HEIGHT = 48;

    /// Time that can be spent on drawing thumbnails before other events get their turn, in milliseconds
    enum REFRESH_BUDGET_MS = 8;
    /// Same priority that GTK uses for drawing so that neither of them has to wait for the other to finish
    enum REFRESH_PRIORITY = 120;
    /// How often to check for outdated thumbnails while the sidebar is open, in milliseconds
    enum REFRESH_INTERVAL_MS = 1000;

    /// The default of GTK is 250 which makes opening the sidebar feel slow
    enum TRANSITION_MS = 120;

    int thumbnailWidth = MIN_THUMBNAIL_WIDTH;
    int thumbnailHeight = MIN_THUMBNAIL_WIDTH * 9 / 16;

    // Rows that still have to be checked
    SideBarRow[] refreshQueue;
    uint refreshIdleID;
    uint refreshTimeoutID;

    // Scroll to the selected row as soon as the position of the rows is known
    bool scrollPending;

    /**
     * Determines the size of the thumbnails. When there are a lot of sessions they are made smaller, within
     * reason, so that more of them are visible without having to scroll.
     */
    void updateThumbnailSize(size_t count, int width, int height) {
        if (width <= 1 || height <= 1 || count == 0) return;
        double ratio = to!double(height) / width;
        double available = (to!double(height) / count - ROW_EXTRA_HEIGHT) / ratio;
        double desired = min(width * THUMBNAIL_FACTOR, MAX_THUMBNAIL_WIDTH, available);
        thumbnailWidth = to!int(max(desired, MIN_THUMBNAIL_WIDTH));
        // Windows can be much taller then they are wide
        thumbnailHeight = clamp(to!int(thumbnailWidth * ratio), 20, thumbnailWidth * 2);
    }

    /**
     * Check all rows for outdated thumbnails and redraw them when the application has nothing better to do,
     * starting with the rows closest to the selected one since those are the ones that are visible.
     */
    void queueRefresh() {
        SideBarRow[] rows = getRows();
        ListBoxRow selected = lbSessions.getSelectedRow();
        int index = (selected is null) ? 0 : selected.getIndex();
        int[] distances = new int[](rows.length);
        foreach (i, row; rows) distances[i] = abs(cast(int) i - index);
        sort!((a, b) => a[0] < b[0], SwapStrategy.stable)(zip(distances, rows));
        refreshQueue = rows;
        if (refreshIdleID == 0 && refreshQueue.length > 0) {
            refreshIdleID = threadsAddIdleDelegate(&refreshThumbnails, REFRESH_PRIORITY);
        }
    }

    bool refreshThumbnails() {
        StopWatch timer = StopWatch(AutoStart.yes);
        while (refreshQueue.length > 0) {
            SideBarRow row = refreshQueue[0];
            refreshQueue = refreshQueue[1 .. $];
            row.updateThumbnail(thumbnailWidth, thumbnailHeight);
            if (refreshQueue.length > 0 && timer.peek.total!"msecs" >= REFRESH_BUDGET_MS) return true;
        }
        refreshIdleID = 0;
        return false;
    }

    void startRefresh() {
        queueRefresh();
        if (refreshTimeoutID == 0) {
            refreshTimeoutID = threadsAddTimeoutDelegate(REFRESH_INTERVAL_MS, delegate() {
                queueRefresh();
                return true;
            });
        }
    }

    void stopRefresh() {
        refreshQueue = null;
        if (refreshIdleID > 0) {
            g_source_remove(refreshIdleID);
            refreshIdleID = 0;
        }
        if (refreshTimeoutID > 0) {
            g_source_remove(refreshTimeoutID);
            refreshTimeoutID = 0;
        }
    }

    /**
     * Makes sure that the selected row is visible, preferably in the middle
     */
    void scrollToSelected() {
        ListBoxRow row = lbSessions.getSelectedRow();
        if (row is null) return;
        GtkAllocation allocation;
        row.getAllocation(allocation);
        Adjustment adj = sw.getVadjustment();
        if (allocation.height <= 1 || adj.getPageSize() <= 1) return;
        if (allocation.y < adj.getValue() || allocation.y + allocation.height > adj.getValue() + adj.getPageSize()) {
            // GTK takes care of values that are out of range
            adj.setValue(allocation.y + (allocation.height - adj.getPageSize()) / 2);
        }
    }

    void onRowActivated(ListBoxRow row, ListBox) {
        SideBarRow sr = cast(SideBarRow) row;
        if (sr !is null && !blockSelectedHandler) {
            notifySessionSelected(sr.sessionUUID);
        }
    }

    void notifySessionSelected(string sessionUUID) {
        onSelected.emit(sessionUUID);
    }

    void notifyRequestDetach(string sessionUUID, int x, int y) {
        onSessionDetach.emit(sessionUUID, x, y);
    }

    bool onButtonPress(Event event, Widget w) {
        trace("** Sidebar button press");
        // If button press happened outside of sidebar close it
        // Modified since DND uses eventbox so additional windows in play
        if (event.getWindow() !is null && getWindow() !is null && lbSessions.getWindow() !is null) {
            if (event.getWindow().getWindowStruct() == getWindow().getWindowStruct() || event.getWindow().getWindowStruct() == lbSessions.getWindow().getWindowStruct()) {
                return false;
            }
            GdkWindow[] windows = lbSessions.getWindow().getChildren().toArray!GdkWindow();
            foreach(window; windows) {
                if (event.getWindow().getWindowStruct() == window.getWindowStruct()) {
                    return false;
                }
            }
        }
        trace("Close on button press");
        notifySessionSelected(null);
        return false;
    }

    void removeSession(string sessionUUID) {
        trace("Removing session " ~ sessionUUID);
        SideBarRow row = getRow(sessionUUID);
        if (row !is null) {
            CumulativeResult!bool result = new CumulativeResult!bool();
            onClose.emit(sessionUUID, result);
            // Don't close if listener indicates it didn't close the session
            if (result.isAnyResult(false)) return;
            // Closing the session normally updates the sidebar as well
            if (row.getParent() !is null) {
                removeRow(row);
                reindexSessions();
            }
        } else {
            tracef("Row for sessionUUID %s not found", sessionUUID);
        }
    }

    SideBarRow[] getRows() {
        return gx.gtk.util.getChildren!SideBarRow(lbSessions, false);
    }

    void removeRow(SideBarRow row) {
        gx.util.array.remove(refreshQueue, row);
        lbSessions.remove(row);

        // Releases references so it can be GC'ed
        row.release();

        // Doesn't actually need the destroy but doesn't hurt
        // and provides extra layer of safety
        row.destroy();
    }

    //Re-number the indexes, used after a delete
    void reindexSessions() {
        foreach(i, row; getRows()) {
            row.sessionIndex = i + 1;
        }
    }

    void reorderSessions(string sourceUUID, string targetUUID, bool after = false) {
        if (sourceUUID == targetUUID) return;
        SideBarRow source = getRow(sourceUUID);
        SideBarRow target = getRow(targetUUID);
        if (source is null || target is null) {
            errorf("Unexpected error for DND, source or target row is null %s, %s", sourceUUID, targetUUID);
            return;
        }
        reorderSessions(source, target, after);
    }

    void reorderSessions(SideBarRow source, SideBarRow target, bool after = false) {
        if (source is null || target is null) {
            error("Unexpected error for DND, source or target row is null");
            return;
        }

        CumulativeResult!bool result = new CumulativeResult!bool();
        onRequestReorder.emit(source.sessionUUID, target.sessionUUID, after, result);
        if (result.isAnyResult(false)) return;

        lbSessions.unselectRow(source);
        lbSessions.remove(source);
        int index = target.getIndex();
        if (!after) {
            lbSessions.insert(source, index);
        } else {
            if (index == lbSessions.getChildren().length() -1) {
                lbSessions.add(source);
            } else {
                lbSessions.insert(source, index + 1);
            }
        }
        reindexSessions();
        lbSessions.selectRow(source);
    }

    bool onKeyPress(Event event, Widget w) {
        uint keyval;
        if (event.getKeyval(keyval)) {
            switch (keyval) {
            case GdkKeysyms.GDK_Page_Up:
                if (event.key.state & ModifierType.CONTROL_MASK) {
                    SideBarRow source = cast(SideBarRow)lbSessions.getSelectedRow();
                    if (source is null) {
                        trace("No selected row");
                        return true;
                    }
                    int index = source.getIndex();
                    if (index > 0) {
                        SideBarRow target = cast(SideBarRow)lbSessions.getRowAtIndex(index - 1);
                        reorderSessions(source, target);
                    }
                    return true;
                }
                break;
            case GdkKeysyms.GDK_Page_Down:
                if (event.key.state & ModifierType.CONTROL_MASK) {
                    trace("Moving row down");
                    SideBarRow source = cast(SideBarRow)lbSessions.getSelectedRow();
                    if (source is null) {
                        trace("No selected row");
                        return true;
                    }
                    int index = source.getIndex();
                    if (index < lbSessions.getChildren().length - 1) {
                        SideBarRow target = cast(SideBarRow)lbSessions.getRowAtIndex(index + 1);
                        reorderSessions(source, target, true);
                    }
                    return true;
                }
                break;
            default:
                break;
            }
        }
        return false;
    }

    bool onKeyRelease(Event event, Widget w) {
        uint keyval;
        if (event.getKeyval(keyval)) {
            switch (keyval) {
            //If escape key is pressed, close sidebar
            case GdkKeysyms.GDK_Escape:
                notifySessionSelected(null);
                break;
            case GdkKeysyms.GDK_0:
            ..
            case GdkKeysyms.GDK_9:
                int num = keyval - GdkKeysyms.GDK_0 - 1;
                // Zero comes after nine on the keyboard, it's the tenth session
                if (num == -1) num = 9;
                ListBoxRow row = lbSessions.getRowAtIndex(num);
                if (row !is null) {
                    lbSessions.selectRow(row);
                    SideBarRow sr = cast(SideBarRow) row;
                    if (sr !is null && !blockSelectedHandler) {
                        notifySessionSelected(sr.sessionUUID);
                    }
                }
                break;
            default:
                //Ignore other keys
            }
        }
        return false;
    }

    /*
     * Attempt to wrap navigation when hitting edges, works but subsequent navigation becomes wonky
     */
    /*
    bool onKeyNavFailed(GtkDirectionType direction, Widget) {
        trace("OnKeyNavFailed called");
        SideBarRow[] rows = gx.gtk.util.getChildren!(SideBarRow)(lbSessions, false);
        switch (direction) {
            case GtkDirectionType.DOWN:
                if (lbSessions.getSelectedRow() == rows[rows.length - 1]) {
                    lbSessions.selectRow(rows[0]);
                    return false;
                }
                break;
            case GtkDirectionType.UP:
                if (lbSessions.getSelectedRow() == rows[0]) {
                    lbSessions.selectRow(rows[rows.length - 1]);
                    return false;
                }
                break;
            default:
        }
        trace("OnKeyNavFailed fall through");
        return false;
    }
    */

    SideBarRow getRow(string sessionUUID) {
        foreach(row; getRows()) {
            if (row.sessionUUID == sessionUUID) {
                return row;
            }
        }
        return null;
    }

    void setSidebarPosition() {
        if (gsSettings.getBoolean(SETTINGS_SIDEBAR_RIGHT)) {
            setTransitionType(RevealerTransitionType.SLIDE_LEFT);
            setHalign(GtkAlign.END);
        } else {
            setTransitionType(RevealerTransitionType.SLIDE_RIGHT);
            setHalign(GtkAlign.START);
        }
    }

public:
    this() {
        super();

        gsSettings = new GSettings(SETTINGS_ID);
        gsSettings.addOnChanged(delegate(string key, GSettings) {
            if (key == SETTINGS_SIDEBAR_RIGHT) {
                setSidebarPosition();
            }
        });

        addOnButtonPress(&onButtonPress);
        addOnKeyRelease(&onKeyRelease);
        addOnKeyPress(&onKeyPress);

        setHexpand(false);
        setVexpand(true);
        setValign(GtkAlign.FILL);
        setSidebarPosition();
        setTransitionDuration(TRANSITION_MS);

        lbSessions = new ListBox();
        lbSessions.setCanFocus(true);
        lbSessions.setSelectionMode(SelectionMode.BROWSE);
        lbSessions.getStyleContext().addClass("tilix-session-sidebar");
        lbSessions.addOnRowActivated(&onRowActivated);
        //lbSessions.addOnKeynavFailed(&onKeyNavFailed);

        sw = new ScrolledWindow(lbSessions);
        sw.setPolicy(PolicyType.NEVER, PolicyType.AUTOMATIC);
        sw.setShadowType(ShadowType.IN);

        sw.addOnUnmap(delegate(Widget) {
           if (hasGrab()) {
                grabRemove();
                trace("** Unmapped, Removing Sidebar Grab");
           }
            hide();
        });
        lbSessions.addOnSizeAllocate(delegate(GdkRectangle*, Widget) {
            if (scrollPending) {
                scrollPending = false;
                scrollToSelected();
            }
        }, ConnectFlags.AFTER);

        addOnDestroy(delegate(Widget) {
            stopRefresh();
            if (gsSettings !is null) {
                gsSettings.destroy();
                gsSettings = null;
            }
        });

        add(sw);
    }

    /**
     * Updates the rows so that they correspond to the sessions. Rows belong to a specific session and are re-used
     * as long as the session exists, this way the sidebar can show the thumbnail it already has.
     *
     * Params:
     *  sessions = The sessions in the order in which they need to be shown
     *  notifications = The pending notifications by session UUID
     *  width = The width of the area where sessions are displayed, this is used to determine the size of the thumbnails
     *  height = The height of the same area
     */
    void updateSessions(Session[] sessions, SessionNotification[string] notifications, int width, int height) {
        trace("Updating sidebar sessions");
        blockSelectedHandler = true;
        scope (exit) {
            blockSelectedHandler = false;
        }

        updateThumbnailSize(sessions.length, width, height);

        foreach (row; getRows()) {
            if (!sessions.canFind!(session => session.uuid == row.sessionUUID)) {
                removeRow(row);
            }
        }

        foreach (i, session; sessions) {
            int index = cast(int) i;
            SideBarRow row = cast(SideBarRow) lbSessions.getRowAtIndex(index);
            if (row is null || row.sessionUUID != session.uuid) {
                row = getRow(session.uuid);
                if (row is null) {
                    row = new SideBarRow(this, session);
                } else {
                    // Sessions were re-ordered
                    lbSessions.remove(row);
                }
                lbSessions.insert(row, index);
                row.showAll();
            }
            row.sessionIndex = i + 1;
            row.update(session, notifications, thumbnailWidth, thumbnailHeight);
        }
        if (getRevealChild()) queueRefresh();
    }

    void focusSelected() {
        ListBoxRow row = lbSessions.getSelectedRow();
        if (row !is null) row.grabFocus();
    }

    override void setRevealChild(bool revealChild) {
        super.setRevealChild(revealChild);
        if (revealChild) {
            scrollPending = true;
            startRefresh();
            trace("** Show sidebar");
            if (!hasGrab()) {
                grabAdd();
                trace("** Getting Sidebar Grab");
            }
            focusSelected();
        } else {
            stopRefresh();
            trace("** Hide sidebar");
            if (hasGrab()) {
                grabRemove();
                trace("** Removing Sidebar Grab");
            }
        }
    }

    /**
     * Selects the row of the specified session
     */
    void selectSession(string sessionUUID) {
        SideBarRow row = getRow(sessionUUID);
        if (row !is null) {
            lbSessions.selectRow(row);
        }
    }

//Events
public:

    /**
    * Event used when a session is selected, if no session is selected
    * null is returned indicating the sidebar should be closed.
    *
    * Params
    *   sessionUUID = The session identifier
    */
    GenericEvent!(string) onSelected;

    /**
    * Event to request that the specified session be closed, returns
    * true if it was closed, false if not.
    *
    * Params:
    *   sessionUUID = The session identifier
    *   result = Whether the session was closed or not
    */
    GenericEvent!(string, CumulativeResult!bool) onClose;

    /**
     * Event that requests that two sessions be re-ordered, returns
     * true if the re-order was successful, false if not.
     *
     * Params:
     *   sourceUUID = The session that needs to be moved
     *   targetUUID = The target session to move in front of
     */
    GenericEvent!(string, string, bool, CumulativeResult!bool) onRequestReorder;

    /**
     * Event that is called when session requests detach from terminal
     *
     * Params:
     *   sessionUUID - Session to detach
     *   x, y - Coordinates where detach was requested
     */
    GenericEvent!(string, int, int) onSessionDetach;
}

private:

class SideBarRow : ListBoxRow {
private:
    Session session;
    string _sessionUUID;
    SideBar sidebar;
    EventBox eb;
    Button btnClose;
    Image img;
    Label lblIndex;
    Label lblName;
    Label lblTerminalCount;
    Label lblNCount;

    gulong[] ebEventHandlerId;
    gulong closeButtonHandler;

    // The thumbnail and what it was drawn from
    Surface thumbnail;
    size_t thumbnailHash;

    bool isRootWindow = false;

    enum DRAG_ICON_OPACITY = 0.85;

    void createUI() {
        img = new Image();
        img.getStyleContext().addClass("tilix-session-thumbnail");
        img.setHalign(GtkAlign.CENTER);

        Overlay overlay = new Overlay();
        overlay.setHalign(GtkAlign.CENTER);
        overlay.add(img);

        // Label with notification count
        lblNCount = new Label("");
        lblNCount.getStyleContext().addClass("tilix-session-notification-count");
        lblNCount.setHalign(GtkAlign.START);
        lblNCount.setValign(GtkAlign.START);
        setAllMargins(lblNCount, 4);
        lblNCount.setNoShowAll(true);
        overlay.addOverlay(lblNCount);

        //Add Close Button
        btnClose = new Button("window-close-symbolic", IconSize.MENU);
        btnClose.getStyleContext().addClass("tilix-sidebar-close-button");
        btnClose.setTooltipText(_("Close"));
        btnClose.setRelief(ReliefStyle.NONE);
        btnClose.setFocusOnClick(false);
        btnClose.setCanFocus(false);
        btnClose.setHalign(GtkAlign.END);
        btnClose.setValign(GtkAlign.START);
        setAllMargins(btnClose, 4);
        overlay.addOverlay(btnClose);

        // Everything describing the session goes below the thumbnail so it does not cover the terminals
        lblIndex = new Label("");
        lblIndex.getStyleContext().addClass("tilix-session-index");
        lblIndex.setValign(GtkAlign.CENTER);

        lblName = new Label("");
        lblName.setEllipsize(PangoEllipsizeMode.END);
        // Without a limit a long name determines the width of the sidebar
        lblName.setMaxWidthChars(1);
        lblName.setXalign(0.0);
        lblName.setHexpand(true);
        lblName.getStyleContext().addClass("tilix-session-name");

        lblTerminalCount = new Label("");
        lblTerminalCount.getStyleContext().addClass("dim-label");
        lblTerminalCount.getStyleContext().addClass("tilix-session-terminal-count");
        lblTerminalCount.setNoShowAll(true);

        Box bCaption = new Box(Orientation.HORIZONTAL, 6);
        bCaption.add(lblIndex);
        bCaption.add(lblName);
        bCaption.add(lblTerminalCount);

        Box box = new Box(Orientation.VERTICAL, 4);
        setAllMargins(box, 6);
        box.add(overlay);
        box.add(bCaption);

        //Setup drag and drop
        eb = new EventBox();
        eb.add(box);
        // Drag and Drop
        TargetEntry[] targets = [new TargetEntry(SESSION_DND, TargetFlags.SAME_APP, 0)];
        eb.dragSourceSet(ModifierType.BUTTON1_MASK, targets, DragAction.MOVE);
        eb.dragDestSet(DestDefaults.ALL, targets, DragAction.MOVE);
        ebEventHandlerId ~= eb.addOnDragDataGet(&onRowDragDataGet);
        ebEventHandlerId ~= eb.addOnDragDataReceived(&onRowDragDataReceived);
        ebEventHandlerId ~= eb.addOnDragBegin(&onRowDragBegin);
        ebEventHandlerId ~= eb.addOnDragFailed(&onRowDragFailed);
        // This one is not disconnected with the others, it has to be called even if the
        // session disappears while it is being dragged
        eb.addOnDragEnd(&onRowDragEnd);

        add(eb);

        closeButtonHandler = btnClose.addOnClicked(delegate(Button) {
            if (sidebar !is null) sidebar.removeSession(_sessionUUID);
        });
    }

    /**
     * GTK owns the window that is used to show the icon and gets rid of it when the drag ends, see the
     * comments in the Terminal class for why it's important not to use our own.
     */
    void onRowDragBegin(DragContext dc, Widget widget) {
        isRootWindow = false;
        if (thumbnail is null) return;
        int width, height;
        img.getSizeRequest(width, height);
        Surface surface = createSurfaceForWidget(this, width, height, true);
        scope(exit) surface.destroy();
        Context cr = Context.create(surface);
        cr.setSourceSurface(thumbnail, 0, 0);
        cr.paintWithAlpha(DRAG_ICON_OPACITY);
        cr.destroy();
        DragAndDrop.dragSetIconSurface(dc, surface);
    }

    void onRowDragEnd(DragContext dc, Widget widget) {
        if (isRootWindow && sidebar !is null && sidebar.notifyIsActionAllowed(ActionType.DETACH_SESSION)) {
            detachSessionOnDrop(dc);
        }
        isRootWindow = false;

        // Under Wayland needed to fix cursor sticking due to
        // GtkD holding reference to GTK DragReference
        dc.destroy();
    }

    /**
     * Called when drag failed, used this to detach a session into a new window
     */
    bool onRowDragFailed(DragContext dc, GtkDragResult dr, Widget widget) {
        trace("Drag Failed with ", dr);
        isRootWindow = false;
        // Only dropping the session somewhere outside of a window detaches it, the user pressing escape
        // or some other application taking over the mouse does not
        if (dr != GtkDragResult.NO_TARGET || sidebar is null) return false;
        // The mouse moved a bit while clicking on the session
        if (isPointerOver(sidebar, dc.getDevice())) return false;
        //Only allow detach if whole hierarchy agrees (application, window, session)
        if (sidebar.notifyIsActionAllowed(ActionType.DETACH_SESSION)) {
            if (detachSessionOnDrop(dc)) return true;
        }
        return false;
    }

    bool detachSessionOnDrop(DragContext dc) {
        trace("Detaching session");
        Screen screen;
        int x, y;
        dc.getDevice().getPosition(screen, x, y);
        //Detach here
        sidebar.notifyRequestDetach(sessionUUID, x, y);
        return true;
    }

    void onRowDragDataGet(DragContext dc, SelectionData data, uint info, uint time, Widget widget) {
        GdkAtom gdkAtom = data.getTarget();
        string name = gdk.Atom.name(gdkAtom);
        if (name == "application/x-rootwindow-drop") {
            trace("onRowDragDataGet Root window drop");
            isRootWindow = true;
        } else {
            tracef("onRowDragDataGet atom: %s", name);
            isRootWindow = false;
        }
        char[] buffer = (sessionUUID ~ '\0').dup;
        data.set(intern(SESSION_DND, false), 8, buffer);

    }

    void onRowDragDataReceived(DragContext dc, int x, int y, SelectionData data, uint info, uint time, Widget widget) {
        // There is no data if the source disappeared
        if (sidebar is null || data.getLength() <= 1) return;
        string sourceUUID = data.getDataWithLength()[0 .. $ - 1].idup;
        tracef("Session UUID %s dropped", sourceUUID);
        // Dropping on the bottom half inserts it after this one, otherwise it's impossible to move a session to the end
        sidebar.reorderSessions(sourceUUID, sessionUUID, y > widget.getAllocatedHeight() / 2);
    }

public:
    this(SideBar sidebar, Session session) {
        super();
        this.sidebar = sidebar;
        this.session = session;
        _sessionUUID = session.uuid;
        createUI();
    }

    debug(Destructors) {
        ~this() {
            import std.stdio: writeln;
            writeln("******** SideBarRow Destructor");
        }
    }

    /**
     * Cleans up references so row can be GC'ed. There was an issue with
     * with the row holding the sidebar reference preventing it from being
     * garbage collected. We disconnect the event handlers that use that reference
     * and then set the reference to null.
     */
    void release() {
        foreach(id; ebEventHandlerId) {
            Signals.handlerDisconnect(eb, id);
        }
        ebEventHandlerId.length = 0;
        if (closeButtonHandler > 0) {
            Signals.handlerDisconnect(btnClose, closeButtonHandler);
            closeButtonHandler = 0;
        }
        sidebar = null;
        session = null;
        if (thumbnail !is null) {
            img.clear();
            thumbnail.destroy();
            thumbnail = null;
        }
    }

    /**
     * Updates everything except for the thumbnail
     */
    void update(Session session, SessionNotification[string] notifications, int width, int height) {
        this.session = session;
        img.setSizeRequest(width, height);

        string name = session.displayName;
        if (lblName.getText() != name) {
            lblName.setText(name);
            lblName.setTooltipText(name);
        }
        lblTerminalCount.setText(format("\u00d7%d", session.terminalCount));
        lblTerminalCount.setVisible(session.terminalCount > 1);

        SessionNotification* sn = session.uuid in notifications;
        if (sn !is null && sn.messages.length > 0) {
            lblNCount.setText(to!string(sn.messages.length));
            string tooltip;
            foreach (i, message; sn.messages) {
                if (i > 0) {
                    tooltip ~= "\n\n";
                }
                tooltip ~= message._body;
            }
            lblNCount.setTooltipText(tooltip);
            lblNCount.show();
        } else {
            lblNCount.hide();
        }
    }

    /**
     * Draws the thumbnail, does nothing if the one it has is still up to date
     */
    void updateThumbnail(int width, int height) {
        if (session is null || session.inDestruction()) return;
        session.prepareThumbnail();
        size_t hash = hashOf(width, hashOf(height, hashOf(getScaleFactor(), session.thumbnailHash)));
        if (thumbnail !is null && hash == thumbnailHash) return;

        Surface surface = createSurfaceForWidget(this, width, height);
        Context cr = Context.create(surface);
        session.drawThumbnail(cr, width, height);
        cr.destroy();
        // The image has its own reference to the surface
        img.setFromSurface(surface);
        if (thumbnail !is null) thumbnail.destroy();
        thumbnail = surface;
        thumbnailHash = hash;
    }

    @property string sessionUUID() {
        return _sessionUUID;
    }

    @property void sessionIndex(ulong value) {
        lblIndex.setText(to!string(value));
    }
}
