#ifndef XRG_AITOKEN_PLOT_H
#define XRG_AITOKEN_PLOT_H

#include "../collectors/aitoken_collector.h"
#include "../core/preferences.h"
#include <cairo.h>

/* Paint history and gauge. Return the width available for the text overlay. */
gint xrg_aitoken_draw_plot(cairo_t *cr, const XRGPreferences *prefs,
                           XRGAITokenCollector *collector, gint width, gint height);

void xrg_aitoken_draw_heading(cairo_t *cr, gint width, gint height, gdouble tokens_per_second);

#endif
