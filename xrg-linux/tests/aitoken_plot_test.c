#include "widgets/aitoken_plot.h"
#include <stdint.h>

/* Exercise the production Cairo renderer and the same ring buffers used by GTK. */
static void add_sample(XRGAITokenCollector *collector, double codex, double hermes) {
    xrg_dataset_add_value(xrg_aitoken_collector_get_claude_dataset(collector), 0);
    xrg_dataset_add_value(xrg_aitoken_collector_get_codex_dataset(collector), codex);
    xrg_dataset_add_value(xrg_aitoken_collector_get_gemini_dataset(collector), 0);
    xrg_dataset_add_value(xrg_aitoken_collector_get_ollama_dataset(collector), 0);
    xrg_dataset_add_value(xrg_aitoken_collector_get_hermes_dataset(collector), hermes);
    xrg_dataset_add_value(xrg_aitoken_collector_get_total_dataset(collector), codex + hermes);
}

static int colored_rows(XRGAITokenCollector *collector, XRGPreferences *prefs, int height) {
    const int width = 120;
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
    cairo_t *cr = cairo_create(surface);
    cairo_set_source_rgb(cr, 0, 0, 0);
    cairo_paint(cr);
    int bar_x = xrg_aitoken_draw_plot(cr, prefs, collector, width, height);
    cairo_surface_flush(surface);
    /* At this fixed width the gauge occupies the rightmost 20 pixels. Inspect
       that region even when the renderer says it reserved no gauge space. */
    int colored = 0, visible_rows = 0;
    for (int y = 1; y < height - 1; y++) {
        uint32_t *row = (uint32_t *)(cairo_image_surface_get_data(surface) +
                                     y * cairo_image_surface_get_stride(surface));
        gboolean visible = FALSE, active = FALSE;
        for (int x = width - 20; x < width - 1; x++) {
            uint32_t rgb = row[x] & 0xffffff;
            visible |= rgb != 0;
            active |= (rgb >> 16) != (rgb & 0xff);
        }
        visible_rows += visible;
        colored += active;
    }
    if (prefs->show_activity_bars) {
        g_assert_cmpint(bar_x, ==, width - 20);
        g_assert_cmpint(visible_rows, ==, height - 2);
    } else {
        g_assert_cmpint(bar_x, ==, width);
        g_assert_cmpint(visible_rows, ==, 0);
    }
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    return colored;
}

int main(void) {
    for (int height = 18; height <= 108; height += 90) {
        for (int style = XRG_GRAPH_STYLE_SOLID; style <= XRG_GRAPH_STYLE_HOLLOW; style++) {
            XRGAITokenCollector *collector = xrg_aitoken_collector_new(24);
            XRGPreferences prefs = {0};
            prefs.activity_bar_style = style;
            prefs.text_color = (GdkRGBA){1, 1, 1, 1};
            prefs.graph_fg2_color = (GdkRGBA){1, 0, 0, 1};
            prefs.graph_fg3_color = (GdkRGBA){0, 1, 0, 1};
            g_assert_cmpint(colored_rows(collector, &prefs, height), ==, 0);
            prefs.show_activity_bars = TRUE;
            g_assert_cmpint(colored_rows(collector, &prefs, height), ==, 0);
            add_sample(collector, 60000, 0);
            int peak = colored_rows(collector, &prefs, height);
            g_assert_cmpint(peak, >=, style == XRG_GRAPH_STYLE_SOLID ? height - 2 : 1);
            add_sample(collector, 0, 6);
            g_assert_cmpint(colored_rows(collector, &prefs, height), ==, 1);
            add_sample(collector, 0, 0);
            g_assert_cmpint(colored_rows(collector, &prefs, height), ==, 0);
            xrg_aitoken_collector_free(collector);
        }
    }
    g_print("Full and compact AI gauges passed peak, 0.1 tok/s, idle and disabled checks in all four styles.\n");
    return 0;
}
