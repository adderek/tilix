/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.usage;

import core.stdc.errno : errno;
import core.sys.posix.fcntl : open, O_APPEND, O_CREAT, O_NOFOLLOW, O_WRONLY;
import core.sys.posix.unistd : posixClose = close, posixWrite = write;

import std.algorithm : sort;
import std.array : appender;
import std.datetime : Clock, Date;
import std.experimental.logger;
import std.file : exists, isDir;
import std.format : format;
import std.path : buildPath, expandTilde;
import std.process : environment;
import std.string : toStringz;

import glib.c.functions : g_timeout_add_seconds, g_source_remove;
import glib.c.types : GSourceFunc;

import gx.gtk.actions : onActionUsed;

/*
 * Local counter of used features: which ones are worth work, which are dead.
 *
 * Opt-in: counts only when the directory $XDG_STATE_HOME/tilix/usage exists at
 * startup. Nothing is sent anywhere. Only fixed names written in the source
 * are recorded, never titles, paths, commands or other terminal content.
 *
 * usage.tsv lines are increments, "date<TAB>name<TAB>count", appended with one
 * write, so several tilix processes can share the file. Sum them to read it.
 */

private:

enum FLUSH_SECONDS = 5 * 60;

bool enabled = false;
uint timerId = 0;
string usageFile;
ulong[string][string] counts; // date -> name -> count

string usageDir() {
    string state = environment.get("XDG_STATE_HOME", "");
    if (state.length == 0) state = expandTilde("~/.local/state");
    return buildPath(state, "tilix", "usage");
}

string formatCounts(ulong[string][string] data) {
    auto result = appender!string();
    foreach (date; data.keys.sort()) {
        foreach (name; data[date].keys.sort()) {
            result.put(format("%s\t%s\t%d\n", date, name, data[date][name]));
        }
    }
    return result.data;
}

void flush() {
    if (counts.length == 0) return;
    string text = formatCounts(counts);
    int fd = open(usageFile.toStringz, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 384 /* 0600 */);
    if (fd < 0) {
        warningf("Cannot open %s, errno=%d", usageFile, errno);
        return;
    }
    scope (exit) posixClose(fd);
    if (posixWrite(fd, text.ptr, text.length) != text.length) {
        warningf("Cannot write %s, errno=%d", usageFile, errno);
    }
    // Dropped also after a partial write: a retry would count twice
    counts = null;
}

extern (C) int onFlushTimer(void*) {
    try {
        flush();
    } catch (Exception e) {
        warning("Usage flush failed: " ~ e.msg);
    }
    return 1;
}

public:

/// Count one use of a feature. Name must be a constant, not user content.
void countUsage(string name) {
    if (!enabled) return;
    counts.require((cast(Date) Clock.currTime()).toISOExtString())[name]++;
}

void startUsage() {
    string dir = usageDir();
    if (enabled || !exists(dir) || !isDir(dir)) return;
    usageFile = buildPath(dir, "usage.tsv");
    enabled = true;
    onActionUsed = (string name) { countUsage("action." ~ name); };
    timerId = g_timeout_add_seconds(FLUSH_SECONDS, cast(GSourceFunc) &onFlushTimer, null);
    countUsage("start");
}

void stopUsage() {
    if (!enabled) return;
    if (timerId > 0) g_source_remove(timerId);
    timerId = 0;
    onFlushTimer(null);
    onActionUsed = null;
    enabled = false;
}

unittest {
    ulong[string][string] data;
    data.require("2026-12-26")["b"]++;
    data.require("2026-12-25")["b"]++;
    data.require("2026-12-25")["a"] += 2;
    assert(formatCounts(data) == "2026-12-25\ta\t2\n2026-12-25\tb\t1\n2026-12-26\tb\t1\n");
    assert(formatCounts(null) == "");
}
