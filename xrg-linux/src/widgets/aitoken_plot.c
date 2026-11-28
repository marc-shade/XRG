#include "aitoken_plot.h"
#include <math.h>

static GdkRGBA blend(GdkRGBA a, GdkRGBA b) {
    return (GdkRGBA){(a.red + b.red) / 2, (a.green + b.green) / 2,
                     (a.blue + b.blue) / 2, (a.alpha + b.alpha) / 2};
}

/* Both graphs honor the theme's solid, hollow, pixel and dot styles. */
static void draw_segment(cairo_t *cr, XRGGraphStyle style, GdkRGBA color,
                         double x, double top, double width, double height) {
    if (height <= 0 || width <= 0) return;
    gdk_cairo_set_source_rgba(cr, &color);
    if (style == XRG_GRAPH_STYLE_SOLID || height <= 1) {
        cairo_rectangle(cr, x, top, width, height);
        cairo_fill(cr);
    } else if (style == XRG_GRAPH_STYLE_HOLLOW) {
        cairo_rectangle(cr, x, top, width, MIN(1, height));
        cairo_fill(cr);
    } else {
        int step = style == XRG_GRAPH_STYLE_PIXEL ? 4 : 2;
        double dot = style == XRG_GRAPH_STYLE_PIXEL ? 2 : 1;
        for (double y = top; y < top + height; y += step) {
            for (double left = x; left < x + width; left += step) {
                cairo_rectangle(cr, left, y, MIN(dot, x + width - left),
                                MIN(dot, top + height - y));
            }
        }
        cairo_fill(cr);
    }
}

gint xrg_aitoken_draw_plot(cairo_t *cr, const XRGPreferences *prefs,
                           XRGAITokenCollector *collector, gint width, gint height) {
    XRGDataset *total = xrg_aitoken_collector_get_total_dataset(collector);
    XRGDataset *sources[] = {xrg_aitoken_collector_get_claude_dataset(collector),
                             xrg_aitoken_collector_get_codex_dataset(collector),
                             xrg_aitoken_collector_get_gemini_dataset(collector),
                             xrg_aitoken_collector_get_ollama_dataset(collector),
                             xrg_aitoken_collector_get_hermes_dataset(collector)};
    GdkRGBA colors[] = {prefs->graph_fg1_color, prefs->graph_fg2_color, prefs->graph_fg3_color,
                        blend(prefs->graph_fg1_color, prefs->graph_fg3_color),
                        blend(prefs->graph_fg2_color, prefs->graph_fg3_color)};
    gint bar_width = prefs->show_activity_bars ? MIN(20, MAX(0, width / 4)) : 0;
    gint plot_width = width - bar_width;
    gint track_x = plot_width + MIN(2, bar_width);
    gint track_width = MAX(0, width - track_x - 1);
    gint count = xrg_dataset_get_count(total);
    gint inner_height = height - 2;
    if (inner_height < 1 || plot_width < 1) return plot_width;

    /* The history and latest sample both use tokens/minute. Recompute the
       visible peak so an evicted spike can't keep the gauge pinned at zero. */
    double peak = 0;
    for (gint i = 0; i < count; i++) peak = MAX(peak, xrg_dataset_get_value(total, i));

    cairo_save(cr);
    if (track_width > 0) {
        GdkRGBA track = prefs->text_color;
        track.alpha *= 0.25;
        gdk_cairo_set_source_rgba(cr, &track);
        cairo_rectangle(cr, track_x, 1, track_width, inner_height);
        cairo_fill(cr);
    }
    if (peak > 0 && count > 0) {
        double column_width = (double)plot_width / count;
        for (gint i = 0; i < count; i++) {
            double sum = xrg_dataset_get_value(total, i);
            if (sum <= 0) continue;
            double bottom = height - 1;
            double gauge_bottom = bottom;
            double gauge_height = CLAMP(round(inner_height * sum / peak), 1, inner_height);
            double cumulative = 0;
            for (guint p = 0; p < G_N_ELEMENTS(sources); p++) {
                double value = xrg_dataset_get_value(sources[p], i);
                if (value <= 0) continue;
                cumulative += value;
                double top = height - 1 - MIN(inner_height, inner_height * cumulative / peak);
                draw_segment(cr, prefs->aitoken_graph_style, colors[p], i * column_width,
                             top, column_width, bottom - top);
                bottom = top;
                if (track_width > 0 && i == count - 1) {
                    double next = height - 1 - round(gauge_height * MIN(1.0, cumulative / sum));
                    draw_segment(cr, prefs->activity_bar_style, colors[p], track_x, next,
                                 track_width, gauge_bottom - next);
                    gauge_bottom = next;
                }
            }
        }
    }
    cairo_restore(cr);
    return plot_width;
}

void xrg_aitoken_draw_heading(cairo_t *cr, gint width, gint height, gdouble value) {
    char rate[40], label[80];
    if (value >= 1000000) g_snprintf(rate, sizeof(rate), "%.1fM", value / 1000000);
    else if (value >= 1000) g_snprintf(rate, sizeof(rate), "%.1fK", value / 1000);
    else g_snprintf(rate, sizeof(rate), value > 0 && value < 10 ? "%.1f" : "%.0f", value);

    g_snprintf(label, sizeof(label), "AI Tokens  %s tok/s", rate);
    cairo_text_extents_t size;
    cairo_text_extents(cr, label, &size);
    if (size.x_advance > width - 6) g_snprintf(label, sizeof(label), "AI  %s/s", rate);
    cairo_move_to(cr, 5, MIN(15, height - 2));
    cairo_show_text(cr, label);
}
