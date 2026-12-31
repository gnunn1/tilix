/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.terminal.activeprocess;

import core.sys.posix.unistd;

import std.array;
import std.conv;
import std.file;
import std.format;
import std.string;

/**
 * Determines the process that is active in a terminal, i.e. the leader of the foreground
 * process group of the terminal that the shell is attached to.
 *
 * Params:
 *  shellPid = The process ID of the shell that was spawned for the terminal
 *  activePid = Set to the process ID of the active process, this is the shell itself when it is waiting for a command
 *  activeName = Set to the name of the active process
 *
 * Returns: false if the active process could not be determined
 */
bool getActiveProcess(pid_t shellPid, out pid_t activePid, out string activeName) {
    ProcessStat shell;
    if (!readProcessStat(shellPid, shell)) return false;

    ProcessStat active;
    // The group leader may be gone already when the first process of a pipeline has finished
    if (shell.foregroundGroup > 0 && readProcessStat(shell.foregroundGroup, active)) {
        activePid = shell.foregroundGroup;
        activeName = active.name;
    } else {
        activePid = shellPid;
        activeName = shell.name;
    }
    return true;
}

private:

struct ProcessStat {
    string name;
    /// ID of the foreground process group of the controlling terminal, -1 if there is none
    pid_t foregroundGroup = -1;
}

bool readProcessStat(pid_t pid, out ProcessStat stat) {
    string data;
    try {
        data = cast(string) read(format("/proc/%d/stat", pid));
    } catch (FileException) {
        // Process is gone
        return false;
    }
    return parseProcessStat(data, stat);
}

/**
 * Parses the contents of /proc/[pid]/stat, see man 5 proc. The name of the process
 * is in parentheses and can itself contain both spaces and parentheses.
 */
bool parseProcessStat(string data, out ProcessStat stat) {
    ptrdiff_t lpar = data.indexOf('(');
    ptrdiff_t rpar = data.lastIndexOf(')');
    if (lpar < 0 || rpar < lpar) return false;

    // Fields after the name: state, ppid, pgrp, session, tty_nr, tpgid
    string[] fields = data[rpar + 1 .. $].split();
    if (fields.length < 6) return false;
    try {
        stat.foregroundGroup = to!pid_t(fields[5]);
    } catch (ConvException) {
        return false;
    }
    stat.name = data[lpar + 1 .. rpar];
    return true;
}

unittest {
    ProcessStat stat;
    assert(parseProcessStat("42 (bash) S 1 42 42 34816 77 4194304 1", stat));
    assert(stat.name == "bash");
    assert(stat.foregroundGroup == 77);
    // Names are allowed to contain spaces and parentheses
    assert(parseProcessStat("42 (a (b) c) S 1 42 42 0 -1 4194304 1", stat));
    assert(stat.name == "a (b) c");
    assert(stat.foregroundGroup == -1);
    // Truncated or invalid data
    assert(!parseProcessStat("", stat));
    assert(!parseProcessStat("42 (bash) S 1", stat));
    assert(!parseProcessStat("42 (bash) S 1 42 42 0 x 1", stat));
}
