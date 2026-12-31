/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.gtk.threads;

import core.memory;

import std.experimental.logger;

import gdk.Threads;

/**
 * Holds a delegate for the lifetime of a GLib source. A delegate cannot be passed as the user data of a C callback
 * so it is boxed in an instance of this class instead, the instance is kept alive by registering it as a GC root
 * until GLib tells us that the source is gone.
 */
private final class SourceDelegate {
    bool delegate() callback;

    this(bool delegate() callback) {
        this.callback = callback;
    }
}

private extern(C) int invokeSourceDelegate(void* data) nothrow {
    try {
        return (cast(SourceDelegate) data).callback() ? 1 : 0;
    } catch (Exception e) {
        // D exceptions cannot be thrown across C code, stop calling a callback that fails
        try {
            errorf("Unexpected exception occurred in callback: %s", e.msg);
        } catch (Exception) {}
        return 0;
    }
}

/**
 * Called by GLib when the source is removed, whether that is because the callback returned false or because
 * g_source_remove was used.
 */
private extern(C) void releaseSourceDelegate(void* data) nothrow {
    GC.removeRoot(data);
}

private void* retainSourceDelegate(bool delegate() callback) {
    void* data = cast(void*) new SourceDelegate(callback);
    GC.addRoot(data);
    return data;
}

/**
 * Convenience method that allows scheduling a delegate to be executed with gdk.Threads.threadsAddIdle instead of a
 * traditional callback with C linkage.
 *
 * Params:
 *  theDelegate = The delegate to schedule, it is called again for as long as it returns true.
 *  priority = The GLib priority of the source, defaults to G_PRIORITY_DEFAULT_IDLE.
 *
 * Returns: The ID of the source, it can be passed to g_source_remove as long as the delegate has not returned false.
 */
uint threadsAddIdleDelegate(bool delegate() theDelegate, int priority = 200) {
    return gdk.Threads.threadsAddIdleFull(
        priority,
        cast(GSourceFunc) &invokeSourceDelegate,
        retainSourceDelegate(theDelegate),
        cast(GDestroyNotify) &releaseSourceDelegate);
}

/**
 * Convenience method that allows scheduling a delegate to be executed with gdk.Threads.threadsAddTimeout instead of a
 * traditional callback with C linkage.
 *
 * Params:
 *  interval = The time between calls in milliseconds.
 *  theDelegate = The delegate to schedule, it is called again for as long as it returns true.
 *
 * Returns: The ID of the source, it can be passed to g_source_remove as long as the delegate has not returned false.
 */
uint threadsAddTimeoutDelegate(uint interval, bool delegate() theDelegate) {
    return gdk.Threads.threadsAddTimeoutFull(
        0, // G_PRIORITY_DEFAULT
        interval,
        cast(GSourceFunc) &invokeSourceDelegate,
        retainSourceDelegate(theDelegate),
        cast(GDestroyNotify) &releaseSourceDelegate);
}
