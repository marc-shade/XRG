#include "aitoken_collector.h"
#include "aitoken_pricing.h"
#ifndef XRG_CLI_TEST
#include "../core/preferences.h"
#endif
#include <string.h>

#include "aitoken_sources.h"

typedef struct {
    gint64 when;
    guint64 delta[RATE_COUNT];
    XRGReceiptCost cost;
} TokenSample;

typedef struct _XRGTokenMonitor {
    XRGTokenSources *sources;
    GThread *worker;
    gint finished;
    gboolean initialized, has_snapshot;
    gint64 last_scan_started;
    GQueue samples;
    guint64 counters[RATE_COUNT], snapshot[RATE_COUNT];
    AITokenStats result;
    gchar *claude_path, *hermes_path;
    gboolean auto_detect;
} XRGTokenMonitor;

/**
 * Create new AI Token collector
 */
XRGAITokenCollector* xrg_aitoken_collector_new(gint dataset_capacity) {
    XRGAITokenCollector *collector = g_new0(XRGAITokenCollector, 1);

    /* Initialize datasets - total */
    collector->input_tokens_rate = xrg_dataset_new(dataset_capacity);
    collector->output_tokens_rate = xrg_dataset_new(dataset_capacity);
    collector->total_tokens_rate = xrg_dataset_new(dataset_capacity);

    /* Initialize datasets - per provider */
    collector->claude_tokens_rate = xrg_dataset_new(dataset_capacity);
    collector->codex_tokens_rate = xrg_dataset_new(dataset_capacity);
    collector->gemini_tokens_rate = xrg_dataset_new(dataset_capacity);
    collector->hermes_tokens_rate = xrg_dataset_new(dataset_capacity);

    collector->monitor = g_new0(XRGTokenMonitor, 1);
    collector->monitor->sources = xrg_token_sources_new();
    collector->ollama_tokens_rate = xrg_dataset_new(dataset_capacity);

    collector->stats.model_tokens = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
    collector->stats.hermes_model_tokens = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
    collector->auto_detect = TRUE;

    return collector;
}

/**
 * Free AI Token collector
 */
void xrg_aitoken_collector_free(XRGAITokenCollector *collector) {
    if (collector == NULL)
        return;

    XRGTokenMonitor *monitor = collector->monitor;
    if (monitor->worker) g_thread_join(monitor->worker);
    xrg_token_stats_clear(&monitor->result);
    xrg_token_sources_free(monitor->sources);
    g_queue_clear_full(&monitor->samples, g_free);
    g_free(monitor->claude_path);
    g_free(monitor->hermes_path);
    g_free(monitor);
    xrg_dataset_free(collector->ollama_tokens_rate);

    /* Free total datasets */
    xrg_dataset_free(collector->input_tokens_rate);
    xrg_dataset_free(collector->output_tokens_rate);
    xrg_dataset_free(collector->total_tokens_rate);

    /* Free per-provider datasets */
    xrg_dataset_free(collector->claude_tokens_rate);
    xrg_dataset_free(collector->codex_tokens_rate);
    xrg_dataset_free(collector->gemini_tokens_rate);
    xrg_dataset_free(collector->hermes_tokens_rate);

    xrg_token_stats_clear(&collector->stats);
    g_free(collector->jsonl_path);
    g_free(collector->db_path);
    g_free(collector->otel_endpoint);
    g_free(collector->alert_message);
    g_free(collector);
}

/**
 * Set JSONL path
 */
void xrg_aitoken_collector_set_jsonl_path(XRGAITokenCollector *collector, const gchar *path) {
    g_return_if_fail(collector != NULL);

    g_free(collector->jsonl_path);
    collector->jsonl_path = g_strdup(path);
}

/**
 * Set database path
 */
void xrg_aitoken_collector_set_db_path(XRGAITokenCollector *collector, const gchar *path) {
    g_return_if_fail(collector != NULL);

    g_free(collector->db_path);
    collector->db_path = g_strdup(path);
}

/**
 * Set OpenTelemetry endpoint
 */
void xrg_aitoken_collector_set_otel_endpoint(XRGAITokenCollector *collector, const gchar *endpoint) {
    g_return_if_fail(collector != NULL);

    g_free(collector->otel_endpoint);
    collector->otel_endpoint = g_strdup(endpoint);
}

/**
 * Set auto-detect mode
 */
void xrg_aitoken_collector_set_auto_detect(XRGAITokenCollector *collector, gboolean auto_detect) {
    g_return_if_fail(collector != NULL);
    collector->auto_detect = auto_detect;
}

static gpointer read_sources(gpointer data) {
    XRGTokenMonitor *m = data;
    xrg_token_sources_read(m->sources, m->claude_path, m->hermes_path, m->auto_detect,
                           &m->result, m->snapshot);
    g_atomic_int_set(&m->finished, TRUE);
    return NULL;
}

static void start_read(XRGAITokenCollector *collector) {
    XRGTokenMonitor *m = collector->monitor;
    if (m->has_snapshot &&
        (m->auto_detect != collector->auto_detect ||
         g_strcmp0(m->claude_path, collector->jsonl_path) ||
         g_strcmp0(m->hermes_path, collector->db_path))) {
        xrg_token_sources_free(m->sources);
        m->sources = xrg_token_sources_new();
        m->initialized = FALSE;
        m->has_snapshot = FALSE;
        g_queue_clear_full(&m->samples, g_free);
    }
    g_free(m->claude_path);
    g_free(m->hermes_path);
    m->claude_path = g_strdup(collector->jsonl_path);
    m->hermes_path = g_strdup(collector->db_path);
    m->auto_detect = collector->auto_detect;
    g_atomic_int_set(&m->finished, FALSE);
    m->last_scan_started = g_get_monotonic_time();
    m->worker = g_thread_new("xrg-token-usage", read_sources, m);
}

static void record_rates(XRGAITokenCollector *collector, gboolean received) {
    XRGTokenMonitor *m = collector->monitor;
    gint64 now = g_get_monotonic_time();
    gint64 window = 10 * G_USEC_PER_SEC;
    /* The native refresh preference is 0.1 to 5 seconds. Rebaseline on a
       prolonged interruption so pre-suspend activity cannot become a spike. */
    gboolean continuous = collector->last_update_time && now - collector->last_update_time <= window;
    if (!continuous) {
        g_queue_clear_full(&m->samples, g_free);
        m->initialized = FALSE;
    }
    if (received) {
        TokenSample sample = {.when = now, .cost = collector->stats.live_cost};
        gboolean changed = FALSE;
        for (guint i = 0; i < RATE_COUNT; i++) {
            if (m->initialized && continuous && m->snapshot[i] > m->counters[i]) {
                sample.delta[i] = m->snapshot[i] - m->counters[i];
                changed = TRUE;
            }
            m->counters[i] = m->snapshot[i];
        }
        if (changed) {
            TokenSample *entry = g_new(TokenSample, 1);
            *entry = sample;
            g_queue_push_tail(&m->samples, entry);
        }
        m->initialized = TRUE;
        m->has_snapshot = TRUE;
    }
    while (m->samples.head && now - ((TokenSample *)m->samples.head->data)->when >= window)
        g_free(g_queue_pop_head(&m->samples));
    gdouble rates[RATE_COUNT] = {0};
    for (GList *node = m->samples.head; node; node = node->next) {
        TokenSample *sample = node->data;
        for (guint i = 0; i < RATE_COUNT; i++)
            rates[i] += sample->delta[i] * (60.0 * G_USEC_PER_SEC / window);
    }
    XRGDataset *datasets[] = { collector->input_tokens_rate, collector->output_tokens_rate,
        collector->codex_tokens_rate, collector->gemini_tokens_rate, collector->hermes_tokens_rate,
        collector->ollama_tokens_rate };
    gdouble total = 0.0;
    for (guint i = 0; i < RATE_COUNT; i++) {
        xrg_dataset_add_value(datasets[i], rates[i]);
        total += rates[i];
    }
    xrg_dataset_add_value(collector->total_tokens_rate, total);
    xrg_dataset_add_value(collector->claude_tokens_rate, rates[RATE_INPUT] + rates[RATE_OUTPUT]);
    collector->last_update_time = now;
}

static void collect(XRGAITokenCollector *collector, gboolean wait) {
    XRGTokenMonitor *m = collector->monitor;
    if (!m->worker && (wait || !m->last_scan_started || g_get_monotonic_time()-m->last_scan_started >= G_USEC_PER_SEC))
        start_read(collector);
    gboolean received = m->worker && (wait || g_atomic_int_get(&m->finished));
    if (received) {
        g_thread_join(m->worker);
        m->worker = NULL;
        xrg_token_stats_clear(&collector->stats);
        collector->stats = m->result;
        m->result = (AITokenStats){0};
        collector->hermes_cost.total_cost = collector->stats.hermes_cost_usd;
    }
    record_rates(collector, received);
    if (received && !wait && g_get_monotonic_time() - m->last_scan_started >= G_USEC_PER_SEC)
        start_read(collector);
}

gboolean xrg_aitoken_collector_is_ready(const XRGAITokenCollector *collector) {
    return collector && collector->monitor->has_snapshot;
}

void xrg_aitoken_collector_update(XRGAITokenCollector *collector) {
    g_return_if_fail(collector != NULL);
    collect(collector, FALSE);
}

void xrg_aitoken_collector_update_sync(XRGAITokenCollector *collector) {
    g_return_if_fail(collector != NULL);
    collect(collector, TRUE);
}

XRGDataset *xrg_aitoken_collector_get_ollama_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->ollama_tokens_rate;
}

guint64 xrg_aitoken_collector_get_ollama_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.ollama_tokens;
}

/**
 * Get total tokens
 */
guint64 xrg_aitoken_collector_get_total_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.total_tokens;
}

/**
 * Get session tokens
 */
guint64 xrg_aitoken_collector_get_session_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.session_input_tokens + collector->stats.session_output_tokens;
}

/**
 * Get input tokens
 */
guint64 xrg_aitoken_collector_get_input_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.total_input_tokens;
}

/**
 * Get output tokens
 */
guint64 xrg_aitoken_collector_get_output_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.total_output_tokens;
}

/**
 * Get tokens per minute
 */
gdouble xrg_aitoken_collector_get_tokens_per_minute(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);

    gint count = xrg_dataset_get_count(collector->total_tokens_rate);
    if (count == 0)
        return 0.0;

    return xrg_dataset_get_value(collector->total_tokens_rate, count - 1);
}

/**
 * Get source name
 */
const gchar* xrg_aitoken_collector_get_source_name(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, "None");

    switch (collector->stats.source_type) {
        case AITOKEN_SOURCE_JSONL:
            return "JSONL";
        case AITOKEN_SOURCE_SQLITE:
            return "SQLite";
        case AITOKEN_SOURCE_OTEL:
            return "OpenTelemetry";
        default:
            return "None";
    }
}

/**
 * Get input dataset
 */
XRGDataset* xrg_aitoken_collector_get_input_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->input_tokens_rate;
}

/**
 * Get output dataset
 */
XRGDataset* xrg_aitoken_collector_get_output_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->output_tokens_rate;
}

/**
 * Get total dataset
 */
XRGDataset* xrg_aitoken_collector_get_total_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->total_tokens_rate;
}

/**
 * Get current model name
 */
const gchar* xrg_aitoken_collector_get_current_model(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->stats.current_model;
}

/**
 * Get model tokens hash table
 * Returns: (transfer none): Hash table mapping model names to ModelTokens structs
 */
GHashTable* xrg_aitoken_collector_get_model_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->stats.model_tokens;
}

/**
 * Get Claude tokens total
 */
guint64 xrg_aitoken_collector_get_claude_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.claude_tokens;
}

/**
 * Get Codex tokens total
 */
guint64 xrg_aitoken_collector_get_codex_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.codex_tokens;
}

/**
 * Get Gemini tokens total
 */
guint64 xrg_aitoken_collector_get_gemini_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.gemini_tokens;
}

/**
 * Get Claude tokens rate dataset
 */
XRGDataset* xrg_aitoken_collector_get_claude_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->claude_tokens_rate;
}

/**
 * Get Codex tokens rate dataset
 */
XRGDataset* xrg_aitoken_collector_get_codex_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->codex_tokens_rate;
}

/**
 * Get Gemini tokens rate dataset
 */
XRGDataset* xrg_aitoken_collector_get_gemini_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->gemini_tokens_rate;
}

/**
 * Get Hermes total tokens
 */
guint64 xrg_aitoken_collector_get_hermes_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0);
    return collector->stats.hermes_tokens;
}

/**
 * Get Hermes tokens rate dataset
 */
XRGDataset* xrg_aitoken_collector_get_hermes_dataset(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->hermes_tokens_rate;
}

/**
 * Get Hermes per-model token table (key: model name, value: ModelTokens*)
 */
GHashTable* xrg_aitoken_collector_get_hermes_model_tokens(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->stats.hermes_model_tokens;
}

/**
 * Get the most-used Hermes model name
 */
const gchar* xrg_aitoken_collector_get_hermes_model(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->stats.hermes_model;
}

/* ============================================================================
 * Cost Tracking Functions
 * ============================================================================ */

/**
 * Get total estimated cost
 */
gdouble xrg_aitoken_collector_get_total_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->total_cost_usd;
}

/**
 * Get session cost
 */
gdouble xrg_aitoken_collector_get_session_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->session_cost_usd;
}

/**
 * Get current spending rate ($/minute)
 */
gdouble xrg_aitoken_collector_get_cost_rate(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->cost_rate_per_minute;
}

/**
 * Get Claude cost
 */
gdouble xrg_aitoken_collector_get_claude_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->claude_cost.total_cost;
}

/**
 * Get Codex cost
 */
gdouble xrg_aitoken_collector_get_codex_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->codex_cost.total_cost;
}

/**
 * Get Gemini cost
 */
gdouble xrg_aitoken_collector_get_gemini_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->gemini_cost.total_cost;
}

/**
 * Get Hermes cost (authoritative cost from Hermes' own DB)
 */
gdouble xrg_aitoken_collector_get_hermes_cost(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, 0.0);
    return collector->hermes_cost.total_cost;
}

/**
 * Get Claude cap usage as percentage (0.0-1.0+)
 */
gdouble xrg_aitoken_collector_get_claude_cap_usage(XRGAITokenCollector *collector, guint64 cap) {
    g_return_val_if_fail(collector != NULL, 0.0);
    if (cap == 0) return 0.0;
    return (gdouble)collector->stats.claude_tokens / cap;
}

/**
 * Get Codex cap usage as percentage (0.0-1.0+)
 */
gdouble xrg_aitoken_collector_get_codex_cap_usage(XRGAITokenCollector *collector, guint64 cap) {
    g_return_val_if_fail(collector != NULL, 0.0);
    if (cap == 0) return 0.0;
    return (gdouble)collector->stats.codex_tokens / cap;
}

/**
 * Get Gemini cap usage as percentage (0.0-1.0+)
 */
gdouble xrg_aitoken_collector_get_gemini_cap_usage(XRGAITokenCollector *collector, guint64 cap) {
    g_return_val_if_fail(collector != NULL, 0.0);
    if (cap == 0) return 0.0;
    return (gdouble)collector->stats.gemini_tokens / cap;
}

/**
 * Check if an alert has been triggered
 */
gboolean xrg_aitoken_collector_has_alert(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, FALSE);
    return collector->alert_triggered;
}

/**
 * Get alert message
 */
const gchar* xrg_aitoken_collector_get_alert_message(XRGAITokenCollector *collector) {
    g_return_val_if_fail(collector != NULL, NULL);
    return collector->alert_message;
}

/**
 * Clear alert state
 */
void xrg_aitoken_collector_clear_alert(XRGAITokenCollector *collector) {
    g_return_if_fail(collector != NULL);
    collector->alert_triggered = FALSE;
    g_free(collector->alert_message);
    collector->alert_message = NULL;
}

#ifndef XRG_CLI_TEST
/**
 * Update cost calculations based on preferences
 */
void xrg_aitoken_collector_update_costs(XRGAITokenCollector *collector,
                                        XRGPreferences *prefs) {
    g_return_if_fail(collector != NULL);
    g_return_if_fail(prefs != NULL);

    /* Price just the same trailing, baselined receipts used by the token graph.
       A redraw can reprice the window but cannot consume a sample. */
    XRGReceiptCost window = {0};
    guint64 codex_activity = 0, gemini_activity = 0;
    for (GList *node = collector->monitor->samples.head; node; node = node->next) {
        TokenSample *sample = node->data;
        window.claude_known_usd += sample->cost.claude_known_usd;
        window.claude_unpriced.input_tokens += sample->cost.claude_unpriced.input_tokens;
        window.claude_unpriced.output_tokens += sample->cost.claude_unpriced.output_tokens;
        window.hermes_usd += sample->cost.hermes_usd;
        codex_activity += sample->delta[RATE_CODEX];
        gemini_activity += sample->delta[RATE_GEMINI];
    }
    double window_cost = window.hermes_usd;
    collector->claude_cost.total_cost = 0;
    collector->codex_cost.total_cost = 0;
    collector->gemini_cost.total_cost = 0;

    /* Calculate Claude costs */
    if (prefs->aitoken_claude_billing_mode == XRG_AITOKEN_BILLING_API) {
        /* API billing - calculate actual cost */
        gdouble input_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_claude_input_price : 0.003;
        gdouble output_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_claude_output_price : 0.015;

        window_cost += window.claude_known_usd + calculate_token_cost(
            window.claude_unpriced.input_tokens, window.claude_unpriced.output_tokens, input_price, output_price);
        /* If we have per-model tokens, use model-specific pricing */
        if (collector->stats.claude_models && g_hash_table_size(collector->stats.claude_models) > 0) {
            collector->claude_cost.total_cost = 0.0;
            GHashTableIter iter;
            gpointer key, value;
            g_hash_table_iter_init(&iter, collector->stats.claude_models);
            while (g_hash_table_iter_next(&iter, &key, &value)) {
                const gchar *model_name = (const gchar *)key;
                ModelTokens *mt = (ModelTokens *)value;

                /* Get model-specific pricing */
                gdouble model_input_price, model_output_price;
                if (get_model_pricing(model_name, &model_input_price, &model_output_price)) {
                    collector->claude_cost.total_cost += calculate_token_cost(
                        mt->input_tokens, mt->output_tokens,
                        model_input_price, model_output_price);
                } else {
                    /* Use default pricing */
                    collector->claude_cost.total_cost += calculate_token_cost(
                        mt->input_tokens, mt->output_tokens,
                        input_price, output_price);
                }
            }
        } else {
            /* Use aggregate tokens with default pricing */
            collector->claude_cost.total_cost = calculate_token_cost(
                collector->stats.total_input_tokens,
                collector->stats.total_output_tokens,
                input_price, output_price);
        }
    }
    /* For cap billing, cost is 0 (subscription) */

    /* Calculate Codex costs */
    if (prefs->aitoken_codex_billing_mode == XRG_AITOKEN_BILLING_API) {
        gdouble input_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_codex_input_price : 0.002;
        gdouble output_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_codex_output_price : 0.008;

        /* Codex doesn't provide input/output split, so estimate 50/50 */
        guint64 estimated_input = collector->stats.codex_tokens / 2;
        guint64 estimated_output = collector->stats.codex_tokens - estimated_input;

        window_cost += calculate_token_cost(codex_activity/2, codex_activity-codex_activity/2, input_price, output_price);
        collector->codex_cost.total_cost = calculate_token_cost(
            estimated_input, estimated_output,
            input_price, output_price);
    }

    /* Calculate Gemini costs */
    if (prefs->aitoken_gemini_billing_mode == XRG_AITOKEN_BILLING_API) {
        gdouble input_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_gemini_input_price : 0.000075;
        gdouble output_price = prefs->aitoken_use_custom_pricing ?
            prefs->aitoken_gemini_output_price : 0.0003;

        /* Gemini doesn't provide input/output split, so estimate 50/50 */
        guint64 estimated_input = collector->stats.gemini_tokens / 2;
        guint64 estimated_output = collector->stats.gemini_tokens - estimated_input;

        window_cost += calculate_token_cost(gemini_activity/2, gemini_activity-gemini_activity/2, input_price, output_price);
        collector->gemini_cost.total_cost = calculate_token_cost(
            estimated_input, estimated_output,
            input_price, output_price);
    }

    /*
     * Sum up total cost. Hermes supplies its own authoritative cost from its
     * DB (set in xrg_aitoken_collector_update via read_hermes_tokens), so it is
     * added directly rather than recomputed from a pricing table.
     */
    collector->total_cost_usd = collector->claude_cost.total_cost +
                                collector->codex_cost.total_cost +
                                collector->gemini_cost.total_cost +
                                collector->hermes_cost.total_cost;

    collector->cost_rate_per_minute = window_cost * 6.0; /* Ten-second window. */

    /* Check for alerts */
    gboolean should_alert = FALSE;
    gchar *new_alert = NULL;

    /* Get effective caps - use tier defaults if manual cap is 0 */
    guint64 effective_claude_cap = prefs->aitoken_claude_cap > 0 ?
        prefs->aitoken_claude_cap : get_claude_tier_weekly_cap(prefs->aitoken_claude_tier);
    guint64 effective_codex_cap = prefs->aitoken_codex_cap > 0 ?
        prefs->aitoken_codex_cap : get_codex_tier_weekly_cap(prefs->aitoken_codex_tier);
    guint64 effective_gemini_cap = prefs->aitoken_gemini_cap > 0 ?
        prefs->aitoken_gemini_cap : get_gemini_tier_daily_cap(prefs->aitoken_gemini_tier) * 7; /* Weekly */

    /* Check cap-based alerts */
    if (prefs->aitoken_claude_billing_mode == XRG_AITOKEN_BILLING_CAP &&
        effective_claude_cap > 0) {
        gdouble usage = xrg_aitoken_collector_get_claude_cap_usage(collector, effective_claude_cap);
        if (usage >= prefs->aitoken_alert_threshold && !collector->alert_triggered) {
            should_alert = TRUE;
            new_alert = g_strdup_printf("Claude %s: %.0f%% of cap",
                get_claude_tier_name(prefs->aitoken_claude_tier), usage * 100.0);
        }
    }

    if (prefs->aitoken_codex_billing_mode == XRG_AITOKEN_BILLING_CAP &&
        effective_codex_cap > 0) {
        gdouble usage = xrg_aitoken_collector_get_codex_cap_usage(collector, effective_codex_cap);
        if (usage >= prefs->aitoken_alert_threshold && !collector->alert_triggered) {
            should_alert = TRUE;
            gchar *codex_alert = g_strdup_printf("Codex %s: %.0f%% of cap",
                get_codex_tier_name(prefs->aitoken_codex_tier), usage * 100.0);
            if (new_alert) {
                gchar *combined = g_strdup_printf("%s | %s", new_alert, codex_alert);
                g_free(new_alert);
                g_free(codex_alert);
                new_alert = combined;
            } else {
                new_alert = codex_alert;
            }
        }
    }

    if (prefs->aitoken_gemini_billing_mode == XRG_AITOKEN_BILLING_CAP &&
        effective_gemini_cap > 0) {
        gdouble usage = xrg_aitoken_collector_get_gemini_cap_usage(collector, effective_gemini_cap);
        if (usage >= prefs->aitoken_alert_threshold && !collector->alert_triggered) {
            should_alert = TRUE;
            gchar *gemini_alert = g_strdup_printf("Gemini %s: %.0f%% of cap",
                get_gemini_tier_name(prefs->aitoken_gemini_tier), usage * 100.0);
            if (new_alert) {
                gchar *combined = g_strdup_printf("%s | %s", new_alert, gemini_alert);
                g_free(new_alert);
                g_free(gemini_alert);
                new_alert = combined;
            } else {
                new_alert = gemini_alert;
            }
        }
    }

    /* Check budget-based alerts (API mode) */
    if (prefs->aitoken_budget_daily > 0 && collector->total_cost_usd >= prefs->aitoken_budget_daily) {
        should_alert = TRUE;
        gchar *budget_alert = g_strdup_printf("Daily budget ($%.2f) exceeded!", prefs->aitoken_budget_daily);
        if (new_alert) {
            gchar *combined = g_strdup_printf("%s | %s", new_alert, budget_alert);
            g_free(new_alert);
            g_free(budget_alert);
            new_alert = combined;
        } else {
            new_alert = budget_alert;
        }
    }

    if (should_alert) {
        collector->alert_triggered = TRUE;
        g_free(collector->alert_message);
        collector->alert_message = new_alert;
    } else {
        g_free(new_alert);
    }
}
#endif /* XRG_CLI_TEST */
