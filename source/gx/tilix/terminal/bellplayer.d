/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.tilix.terminal.bellplayer;

import std.experimental.logger;
import std.format;
import std.string : fromStringz;

import gio.Application;
import gio.Notification;

import glib.ErrorG;
import glib.URI;
import glib.c.functions : g_timeout_add, g_source_remove;
import glib.c.types : GSourceFunc;

import gobject.ObjectG;
import gstreamer.Bin;
import gstreamer.Bus;
import gstreamer.Element;
import gstreamer.GStreamer;
import gstreamer.Message;
import gstreamer.Parse;
import gstreamer.c.types : GstMessageType, GstState;

import gx.i18n.l10n;

/**
 * Plays BEL sounds via GStreamer with optional volume fade-out.
 *
 * The owner must call stop() before dropping the player: the fade timer and the
 * bus watch hold a raw pointer to it, which the GC does not see.
 */
class BellPlayer {
private:
    Element _pipeline;
    Element _volumeEl;
    Bus _bus;
    uint _fadeId = 0;
    double _currentVolume = 1.0;
    double _fadeStep = 0.0;

    static bool _gstInitialized = false;

    static void ensureGstInit() {
        if (!_gstInitialized) {
            string[] empty;
            GStreamer.init(empty);
            _gstInitialized = true;
        }
    }

    void stopInternal() {
        if (_fadeId > 0) {
            g_source_remove(_fadeId);
            _fadeId = 0;
        }
        if (_bus !is null) {
            _bus.removeWatch();
            _bus = null;
        }
        if (_pipeline !is null) {
            _pipeline.setState(GstState.NULL);
            _pipeline = null;
            _volumeEl = null;
        }
        _currentVolume = 1.0;
    }

    extern(C) static bool onFadeTick(BellPlayer self) {
        self._currentVolume -= self._fadeStep;
        if (self._currentVolume <= 0.0) {
            if (self._volumeEl !is null) self._volumeEl.setProperty("volume", 0.0);
            self.stopInternal();
            return false;
        }
        if (self._volumeEl !is null) {
            self._volumeEl.setProperty("volume", self._currentVolume);
        }
        return true;
    }

    /// Start the pipeline and release it, and the audio device, when it ends or fails.
    void start() {
        _bus = _pipeline.getBus();
        _bus.addWatch(delegate(Message msg) {
            switch (msg.type()) {
                case GstMessageType.EOS:
                    stopInternal();
                    return false;
                case GstMessageType.ERROR:
                    ErrorG err;
                    string details;
                    msg.parseError(err, details);
                    string reason = err is null ? details : fromStringz(err.getErrorGStruct().message).idup;
                    errorf("BellPlayer: playback failed: %s", reason);
                    stopInternal();
                    notifyUnavailable(reason);
                    return false;
                default:
                    return true;
            }
        });
        _pipeline.setState(GstState.PLAYING);
    }

    struct Note {
        int freq; // Hz, 0 = silence
        int ms;
    }

    static immutable(Note)[] melody(string level) {
        static immutable Note[] info = [Note(800, 150)];
        static immutable Note[] success = [Note(660, 110), Note(0, 30), Note(990, 200)];
        static immutable Note[] warning = [Note(880, 110), Note(0, 90), Note(880, 110), Note(0, 90), Note(880, 110)];
        static immutable Note[] error = [Note(440, 180), Note(0, 40), Note(294, 350)];
        switch (level) {
            case "success": return success;
            case "warning": return warning;
            case "error": return error;
            default: return info;
        }
    }

    /// One audiotestsrc per note, one buffer long each, played in sequence.
    static string toneDescription(string level) {
        enum rate = 48_000;
        string desc = "concat name=c ! audioconvert ! audioresample ! volume name=vol volume=0.5 ! autoaudiosink";
        foreach (note; melody(level)) {
            desc ~= format(" audiotestsrc %s samplesperbuffer=%d num-buffers=1 ! audio/x-raw,rate=%d,channels=1 ! c.",
                note.freq > 0 ? format("wave=sine freq=%d volume=0.5", note.freq) : "wave=silence",
                rate / 1000 * note.ms, rate);
        }
        return desc;
    }

    /// Tell the user once per process why bells are silent; the log is easily missed.
    static void notifyUnavailable(string reason) {
        static bool notified;
        if (notified) return;
        notified = true;
        auto app = Application.getDefault();
        if (app is null) return;
        Notification n = new Notification(_("Tilix cannot play the bell sound"));
        n.setBody(format(_("A GStreamer plugin may be missing (package gst-plugins-good): %s"), reason));
        app.sendNotification("bell-sound-unavailable", n);
    }

public:
    bool isPlaying() { return _pipeline !is null; }

    void play(string file) {
        stopInternal();
        ensureGstInit();
        try {
            string uri = URI.filenameToUri(file, null);
            string desc = format(`uridecodebin uri="%s" ! audioconvert ! audioresample ! volume name=vol ! autoaudiosink`, uri);
            _pipeline = Parse.launch(desc);
            if (_pipeline is null) return;
            if (auto bin = cast(Bin) _pipeline) {
                _volumeEl = bin.getByName("vol");
            }
            _currentVolume = 1.0;
            if (_volumeEl !is null) _volumeEl.setProperty("volume", _currentVolume);
            start();
        } catch (Exception e) {
            errorf("BellPlayer: failed to play '%s': %s", file, e.msg);
            stopInternal();
            notifyUnavailable(e.msg);
        }
    }

    /**
     * Play a short synthetic melody through GStreamer (no sound file needed).
     * Each level has its own, so they can be told apart by ear.
     */
    void playTone(string level = "info") {
        stopInternal();
        ensureGstInit();
        try {
            _pipeline = Parse.launch(toneDescription(level));
            if (_pipeline is null) return;
            start();
        } catch (Exception e) {
            errorf("BellPlayer: failed to play tone: %s", e.msg);
            stopInternal();
            notifyUnavailable(e.msg);
        }
    }

    /**
     * Gradually reduce volume to zero over durationMs milliseconds, then stop.
     * No-op if not currently playing.
     */
    void fadeOut(int durationMs) {
        if (_pipeline is null) return;
        if (_fadeId > 0) {
            g_source_remove(_fadeId);
            _fadeId = 0;
        }
        int ticks = durationMs / 50;
        if (ticks < 1) ticks = 1;
        _fadeStep = _currentVolume / ticks;
        _fadeId = g_timeout_add(50, cast(GSourceFunc) &onFadeTick, cast(void*) this);
    }

    void stop() { stopInternal(); }
}
