#!/usr/bin/env python3
# Draws a frame around each column of the "columns" Hyprland layout.
#
# columns.lua writes the frames that should be visible right now, per
# monitor and in that monitor's coordinates, to a JSON file. This program shows
# one transparent, click-through layer-shell surface per monitor on the bottom
# layer (above the wallpaper, below windows) and redraws whenever the file
# changes.
#
# File format:
#   {"monitors": [{"name": "DP-2", "x": 0, "y": 0, "layer": "bottom" | "top",
#                  "frames": [{"x": 4, "y": 4, "w": 1272, "h": 1432,
#                              "state": "focus" | "locked" | "normal"}]}]}

import argparse
import json
import math
import os

import cairo
import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GtkLayerShell", "0.1")
from gi.repository import Gdk, GLib, Gtk, GtkLayerShell  # noqa: E402


def rgba(hexstr):
    h = hexstr.lstrip("#")
    if len(h) == 6:
        h += "ff"
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4, 6))


class Frames:
    def __init__(self, args):
        self.path = args.file
        self.width = args.width
        self.radius = args.radius
        self.colors = {
            "normal": rgba(args.color_normal),
            "focus": rgba(args.color_focus),
            "locked": rgba(args.color_locked),
        }
        self.data = {"monitors": []}
        self.mtime = None
        self.windows = {}  # Gdk.Monitor -> Gtk.Window
        self.layers = {}   # Gdk.Monitor -> the layer it's on now

        display = Gdk.Display.get_default()
        display.connect("monitor-added", lambda d, m: self.add_monitor(m))
        display.connect("monitor-removed", lambda d, m: self.remove_monitor(m))
        for i in range(display.get_n_monitors()):
            self.add_monitor(display.get_monitor(i))

        self.poll()
        GLib.timeout_add(args.poll_ms, self.poll)

    def add_monitor(self, monitor):
        win = Gtk.Window()
        GtkLayerShell.init_for_window(win)
        GtkLayerShell.set_namespace(win, "hypr-column-frames")
        GtkLayerShell.set_layer(win, GtkLayerShell.Layer.BOTTOM)
        GtkLayerShell.set_monitor(win, monitor)
        for edge in (GtkLayerShell.Edge.TOP, GtkLayerShell.Edge.BOTTOM,
                     GtkLayerShell.Edge.LEFT, GtkLayerShell.Edge.RIGHT):
            GtkLayerShell.set_anchor(win, edge, True)
        GtkLayerShell.set_exclusive_zone(win, -1)  # cover the whole output
        GtkLayerShell.set_keyboard_mode(win, GtkLayerShell.KeyboardMode.NONE)

        visual = win.get_screen().get_rgba_visual()
        if visual is not None:
            win.set_visual(visual)
        win.set_app_paintable(True)
        win.connect("draw", self.draw, monitor)
        # Click-through: an empty input region.
        win.connect("realize", lambda w: w.input_shape_combine_region(cairo.Region()))
        win.show_all()
        self.windows[monitor] = win
        self.layers[monitor] = "bottom"

    def remove_monitor(self, monitor):
        win = self.windows.pop(monitor, None)
        self.layers.pop(monitor, None)
        if win is not None:
            win.destroy()

    def poll(self):
        try:
            mtime = os.stat(self.path).st_mtime_ns
        except OSError:
            mtime = None
        if mtime != self.mtime:
            self.mtime = mtime
            try:
                with open(self.path) as f:
                    self.data = json.load(f)
            except (OSError, ValueError):
                self.data = {"monitors": []}
            for monitor, win in self.windows.items():
                self.apply_layer(monitor, win)
                win.queue_draw()
        return True

    def monitor_data(self, monitor):
        geo = monitor.get_geometry()
        for m in self.data.get("monitors", []):
            if abs(m.get("x", 0) - geo.x) < 2 and abs(m.get("y", 0) - geo.y) < 2:
                return m
        return {}

    def frames_for(self, monitor):
        return self.monitor_data(monitor).get("frames", [])

    # Below windows normally; above them while a special workspace is open,
    # since its windows cover the regular workspace's (the layout says which).
    def apply_layer(self, monitor, win):
        layer = self.monitor_data(monitor).get("layer", "bottom")
        if layer != self.layers.get(monitor):
            GtkLayerShell.set_layer(win, GtkLayerShell.Layer.TOP if layer == "top"
                                    else GtkLayerShell.Layer.BOTTOM)
            self.layers[monitor] = layer

    def draw(self, widget, cr, monitor):
        cr.set_operator(cairo.OPERATOR_SOURCE)
        cr.set_source_rgba(0, 0, 0, 0)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        cr.set_line_width(self.width)
        half = self.width / 2
        for f in self.frames_for(monitor):
            x, y = f["x"] + half, f["y"] + half
            w, h = f["w"] - self.width, f["h"] - self.width
            if w <= 0 or h <= 0:
                continue
            r = max(0, min(self.radius, w / 2, h / 2))
            cr.new_sub_path()
            cr.arc(x + w - r, y + r, r, -math.pi / 2, 0)
            cr.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
            cr.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
            cr.arc(x + r, y + r, r, math.pi, 3 * math.pi / 2)
            cr.close_path()
            cr.set_source_rgba(*self.colors.get(f.get("state"), self.colors["normal"]))
            cr.stroke()
        return True


def main():
    p = argparse.ArgumentParser(
        description="Draw frames around the columns of the scrolling++ Hyprland layout.")
    p.add_argument("--file", default=os.path.join(
        os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "hypr-columns.json"))
    p.add_argument("--width", type=float, default=2)
    p.add_argument("--radius", type=float, default=12)
    p.add_argument("--color-normal", default="ffffff40")
    p.add_argument("--color-focus", default="89b4faff")
    p.add_argument("--color-locked", default="f38ba8ff")
    p.add_argument("--poll-ms", type=int, default=40)
    Frames(p.parse_args())
    Gtk.main()


if __name__ == "__main__":
    main()
