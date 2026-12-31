/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.gtk.cairo;

import std.algorithm;
import std.conv;
static if (__VERSION__ >= 2075) {
    import std.datetime.date;
    import std.datetime.stopwatch;
} else {
    import std.datetime;
}
import std.experimental.logger;

import cairo.Context;
import cairo.ImageSurface;
import cairo.Surface;

import gdk.Cairo;
import gdk.Pixbuf;
import gdk.RGBA;
import gdk.Screen;
import gdk.Visual;
import gdk.Window: GdkWindow = Window;

import gdkpixbuf.Pixbuf;

import gtkc.cairotypes;

import gobject.c.functions: g_signal_emit_by_name;

import gtk.Widget;

/**
 * Creates an image surface that has the right resolution for the monitor that the widget is on, i.e. on a HiDPI
 * display the surface has more pixels then the requested size while still using the same coordinates.
 *
 * Note that GtkD does not free surfaces when they are garbage collected, the caller must call destroy on it.
 */
Surface createSurfaceForWidget(Widget widget, int width, int height, bool alpha = false) {
    cairo_format_t format = alpha ? cairo_format_t.ARGB32 : cairo_format_t.RGB24;
    GdkWindow window = widget.getWindow();
    if (window !is null) {
        int scale = widget.getScaleFactor();
        return window.createSimilarImageSurface(format, width * scale, height * scale, scale);
    }
    return ImageSurface.create(format, width, height);
}

/**
 * Draws a widget onto a context regardless of whether the widget is mapped, GTK itself refuses to draw anything
 * that is not on screen. This makes it possible to draw the contents of a notebook page that isn't the current one
 * without having to move it to some other window first.
 *
 * Children that are not mapped are not drawn. The widget has to be realized, if it isn't nothing is
 * drawn and false is returned.
 */
bool drawWidget(Widget widget, Context cr) {
    if (!widget.getRealized()) return false;
    cr.save();
    scope(exit) cr.restore();
    int handled;
    g_signal_emit_by_name(widget.getWidgetStruct(), "draw".ptr, cr.getContextStruct(), &handled);
    return true;
}

enum ImageLayoutMode {SCALE, TILE, CENTER, STRETCH};

ImageSurface renderImage(Pixbuf pb, bool alpha = false) {
    cairo_format_t format = alpha?cairo_format_t.ARGB32:cairo_format_t.RGB24;
    ImageSurface surface = ImageSurface.create(format, pb.getWidth(), pb.getHeight());
    Context cr = Context.create(surface);
    scope(exit) {
        cr.destroy();
    }
    setSourcePixbuf(cr, pb, 0, 0);
    cr.setOperator(cairo_operator_t.SOURCE);
    cr.paint();
    return surface;
}

/**
 * Renders an image onto an ImageSurface using different modes
 */
ImageSurface renderImage(Pixbuf pbSource, int outputWidth, int outputHeight, ImageLayoutMode mode, bool alpha = false, cairo_filter_t scaleMode = cairo_filter_t.BILINEAR) {
    ImageSurface surface = renderImage(pbSource);
    scope(exit) {
        surface.destroy();
    }
    return renderImage(surface, outputWidth, outputHeight, mode, alpha, scaleMode);
}

ImageSurface renderImage(ImageSurface isSource, int outputWidth, int outputHeight, ImageLayoutMode mode, bool alpha = false, cairo_filter_t scaleMode = cairo_filter_t.BILINEAR) {
    cairo_format_t format = alpha?cairo_format_t.ARGB32:cairo_format_t.RGB24;
    ImageSurface surface = ImageSurface.create(format, outputWidth, outputHeight);
    Context cr = Context.create(surface);
    scope(exit) {
        cr.destroy();
    }
    if (alpha) {
        cr.setOperator(cairo_operator_t.SOURCE);
    }
    renderImage(cr, isSource, outputWidth, outputHeight, mode, scaleMode);
    return surface;
}

void renderImage(Context cr, ImageSurface isSource, int outputWidth, int outputHeight, ImageLayoutMode mode, cairo_filter_t scaleMode = cairo_filter_t.BILINEAR) {
    StopWatch sw = StopWatch(AutoStart.yes);
    scope (exit) {
        sw.stop();
        static if (__VERSION__ >= 2075) {
            tracef("Total time getting image: %d msecs", sw.peek.total!"msecs");
        }
    }
    final switch (mode) {
        case ImageLayoutMode.SCALE:
            double xScale = to!double(outputWidth) / to!double(isSource.getWidth());
            double yScale = to!double(outputHeight) / to!double(isSource.getHeight());
            double ratio = max(xScale, yScale);
            double xOffset = (outputWidth - (isSource.getWidth() * ratio)) / 2.0;
            double yOffset = (outputHeight - (isSource.getHeight() * ratio)) / 2.0;
            cr.translate(xOffset, yOffset);
            cr.scale(ratio, ratio);
            cr.setSourceSurface(isSource, 0, 0);
            cr.getSource().setFilter(scaleMode);
            cr.paint();
            break;
        case ImageLayoutMode.TILE:
            cr.setSourceSurface(isSource, 0, 0);
            cr.getSource().setExtend(cairo_extend_t.REPEAT);
            cr.paint();
            break;
        case ImageLayoutMode.CENTER:
            double x = (outputWidth - isSource.getWidth())/2;
            double y = (outputHeight - isSource.getHeight())/2;
            cr.translate(x,y);
            cr.setSourceSurface(isSource, 0, 0);
            cr.paint();
            break;
        case ImageLayoutMode.STRETCH:
            double xScale = to!double(outputWidth) / to!double(isSource.getWidth());
            double yScale = to!double(outputHeight) / to!double(isSource.getHeight());
            cr.scale(xScale, yScale);
            cr.setSourceSurface(isSource, 0, 0);
            cr.getSource().setFilter(scaleMode);
            cr.paint();
            break;
    }
}
