/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.terminal.monitor;

import core.sys.posix.unistd;

import std.experimental.logger;

import vtec.vtetypes;

import gx.i18n.l10n;
import gx.gtk.threads;

import gx.tilix.common;
import gx.tilix.terminal.activeprocess;

import gx.tilix.application;

enum MonitorEventType {
    NONE,
    STARTED,
    CHANGED,
    FINISHED
};

/**
 * Class that monitors the shells of the terminals to see if the process running
 * in the foreground has changed and raises an event if so.
 *
 * This deliberately does not use a thread. The D garbage collector runs finalizers
 * on whichever thread happens to trigger a collection, with a second thread that
 * means GTK widgets get released outside of the main thread which crashes sooner or
 * later. Polling is cheap enough to do on the main loop since only two small files in
 * /proc have to be read per terminal rather then having to look at every process.
 */
class ProcessMonitor {
private:

    static struct ProcessStatus {
        pid_t activePid = -1;
        string activeName;
    }

    static ProcessMonitor _instance;

    ProcessStatus[GPid] processes;
    bool running = false;

    bool checkProcesses() {
        // Listeners can add or remove processes so iterate over a copy of the keys
        foreach (gpid; processes.keys) {
            ProcessStatus* status = gpid in processes;
            if (status is null) continue;

            pid_t activePid;
            string activeName;
            if (!getActiveProcess(gpid, activePid, activeName)) continue;
            // The name can change without the pid changing when a process calls exec
            if (activePid == status.activePid && activeName == status.activeName) continue;

            status.activePid = activePid;
            status.activeName = activeName;
            onChildProcess.emit(MonitorEventType.STARTED, gpid, activePid, activeName);
        }
        running = processes.length > 0;
        if (!running) trace("Stopped process monitoring");
        return running;
    }

public:

    /**
     * Add a process for monitoring
     */
    void addProcess(GPid gpid) {
        if (gpid !in processes) {
            processes[gpid] = ProcessStatus.init;
        }
        if (!running) {
            running = true;
            threadsAddTimeoutDelegate(SLEEP_CONSTANT_MS, &checkProcesses);
            trace("Started process monitoring");
        }
    }

    /**
     * Remove a process for monitoring
     */
    void removeProcess(GPid gpid) {
        // Monitoring stops by itself when there is nothing left to monitor
        processes.remove(gpid);
    }

    /**
     * When a process changes inform children
     */
    GenericEvent!(MonitorEventType, GPid, pid_t, string) onChildProcess;

    static @property ProcessMonitor instance() {
        if (!tilix.processMonitor) {
            warningf(_("Process monitoring is not enabled, this should never be called"));
        }
        if (_instance is null) {
            _instance = new ProcessMonitor();
        }
        return _instance;
    }
}

private:

/**
 * Constant used for the interval between checks, in milliseconds
 */
enum SLEEP_CONSTANT_MS = 300;
