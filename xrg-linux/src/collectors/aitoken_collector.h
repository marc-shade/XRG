#ifndef XRG_AITOKEN_COLLECTOR_H
#define XRG_AITOKEN_COLLECTOR_H

#include <glib.h>
#include "../core/dataset.h"

/**
 * XRGAITokenCollector - AI Token usage data collector
 *
 * Collects AI token usage statistics from:
 * - JSONL log files (Claude, OpenAI, etc.)
 * - SQLite databases
 * - OpenTelemetry endpoints
 *
 * Tracks tokens per time window and cumulative usage
 */

typedef enum {
    AITOKEN_SOURCE_NONE,
    AITOKEN_SOURCE_JSONL,
    AITOKEN_SOURCE_SQLITE,
    AITOKEN_SOURCE_OTEL
} AITokenSource;

typedef enum {
    AITOKEN_PROVIDER_CLAUDE,
    AITOKEN_PROVIDER_CODEX,
    AITOKEN_PROVIDER_GEMINI,
    AITOKEN_PROVIDER_HERMES,
    AITOKEN_PROVIDER_OTHER
} AITokenProvider;

typedef struct {
    guint64 input_tokens;
    guint64 output_tokens;
} ModelTokens;

/**
 * Cost tracking per provider
 */
typedef struct {
    gdouble total_cost;          /* Total cost in USD */
    gdouble session_cost;        /* Cost for current session */
    gdouble cost_per_minute;     /* Current spending rate */
    guint64 period_input_tokens; /* Tokens used in current billing period */
    guint64 period_output_tokens;
    gint64 period_start_time;    /* When the current period started */
} ProviderCostStats;

typedef struct {
    gdouble claude_known_usd;
    ModelTokens claude_unpriced;
    gdouble hermes_usd;
} XRGReceiptCost;

typedef struct {
    XRGReceiptCost live_cost;       /* Costs associated with live receipts in this scan. */
    gchar *source_path;
    AITokenSource source_type;
    guint64 total_input_tokens;
    guint64 total_output_tokens;
    guint64 total_tokens;
    guint64 session_input_tokens;
    guint64 session_output_tokens;
    guint64 tokens_last_hour;
    gint64 last_check_time;

    /* Per-model tracking */
    GHashTable *model_tokens;  /* key: model name (gchar*), value: ModelTokens* */
    gchar *current_model;      /* Most recent model used */
    GHashTable *claude_models; /* Claude-only input/output for pricing */

    /* Per-provider tracking */
    guint64 claude_tokens;     /* Claude Code tokens */
    guint64 codex_tokens;      /* OpenAI Codex tokens */
    guint64 gemini_tokens;     /* Google Gemini CLI tokens */
    guint64 other_tokens;      /* Other AI providers */
    guint64 ollama_tokens;     /* Herdr local Codex input and output */

    /*
     * Hermes (https://github.com/...): a local agent framework that records
     * per-session model + token + cost in a SQLite DB (~/.hermes/state.db).
     * Tracked separately because Hermes supplies its own authoritative cost
     * (estimated_cost_usd / actual_cost_usd), so its per-model tokens are kept
     * in a dedicated table to avoid being re-priced by the Claude cost loop.
     */
    guint64 hermes_tokens;          /* Hermes total tokens (input + output) */
    guint64 hermes_input_tokens;    /* Hermes input tokens */
    guint64 hermes_output_tokens;   /* Hermes output tokens */
    gdouble hermes_cost_usd;        /* Hermes cost from its own DB (USD) */
    gchar *hermes_model;            /* Most-used Hermes model (by tokens) */
    GHashTable *hermes_model_tokens;/* key: model name, value: ModelTokens* */
} AITokenStats;

typedef struct _XRGAITokenCollector XRGAITokenCollector;

struct _XRGAITokenCollector {
    /* Token statistics */
    AITokenStats stats;

    /* Datasets for graphing - total */
    XRGDataset *input_tokens_rate;   /* Input tokens per minute */
    XRGDataset *output_tokens_rate;  /* Output tokens per minute */
    XRGDataset *total_tokens_rate;   /* Total tokens per minute */

    /* Datasets for graphing - per provider */
    XRGDataset *claude_tokens_rate;  /* Claude Code tokens per minute */
    XRGDataset *codex_tokens_rate;   /* OpenAI Codex tokens per minute */
    XRGDataset *gemini_tokens_rate;  /* Google Gemini tokens per minute */
    XRGDataset *hermes_tokens_rate;  /* Hermes tokens per minute */

    XRGDataset *ollama_tokens_rate;
    struct _XRGTokenMonitor *monitor;

    /* Configuration */
    gboolean auto_detect;
    gchar *jsonl_path;
    gchar *db_path;
    gchar *otel_endpoint;

    gint64 last_update_time;

    /* Cost tracking per provider */
    ProviderCostStats claude_cost;
    ProviderCostStats codex_cost;
    ProviderCostStats gemini_cost;
    ProviderCostStats hermes_cost;

    /* Aggregate cost tracking */
    gdouble total_cost_usd;       /* Total estimated cost in USD */
    gdouble session_cost_usd;     /* Cost for current session */
    gdouble cost_rate_per_minute; /* Current spending rate ($/min) */

    /* Alert state */
    gboolean alert_triggered;     /* TRUE if budget/cap alert triggered */
    gchar *alert_message;         /* Human-readable alert message */
};

/* Constructor and destructor */
XRGAITokenCollector* xrg_aitoken_collector_new(gint dataset_capacity);
void xrg_aitoken_collector_free(XRGAITokenCollector *collector);

/* Configuration */
void xrg_aitoken_collector_set_jsonl_path(XRGAITokenCollector *collector, const gchar *path);
void xrg_aitoken_collector_set_db_path(XRGAITokenCollector *collector, const gchar *path);
void xrg_aitoken_collector_set_otel_endpoint(XRGAITokenCollector *collector, const gchar *endpoint);
void xrg_aitoken_collector_set_auto_detect(XRGAITokenCollector *collector, gboolean auto_detect);

/* Update methods */
void xrg_aitoken_collector_update(XRGAITokenCollector *collector);
gboolean xrg_aitoken_collector_is_ready(const XRGAITokenCollector *collector);
/* Wait for source reads, for consumers without a GTK event loop. */
void xrg_aitoken_collector_update_sync(XRGAITokenCollector *collector);

/* Getters */
guint64 xrg_aitoken_collector_get_total_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_session_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_input_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_output_tokens(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_tokens_per_minute(XRGAITokenCollector *collector);
const gchar* xrg_aitoken_collector_get_source_name(XRGAITokenCollector *collector);

/* Dataset access */
XRGDataset* xrg_aitoken_collector_get_input_dataset(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_output_dataset(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_total_dataset(XRGAITokenCollector *collector);

/* Model tracking */
const gchar* xrg_aitoken_collector_get_current_model(XRGAITokenCollector *collector);
GHashTable* xrg_aitoken_collector_get_model_tokens(XRGAITokenCollector *collector);

/* Provider-specific getters */
guint64 xrg_aitoken_collector_get_claude_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_codex_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_gemini_tokens(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_hermes_tokens(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_claude_dataset(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_codex_dataset(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_gemini_dataset(XRGAITokenCollector *collector);
XRGDataset* xrg_aitoken_collector_get_hermes_dataset(XRGAITokenCollector *collector);

XRGDataset* xrg_aitoken_collector_get_ollama_dataset(XRGAITokenCollector *collector);
guint64 xrg_aitoken_collector_get_ollama_tokens(XRGAITokenCollector *collector);

/* Hermes per-model tokens (key: model name, value: ModelTokens*) */
GHashTable* xrg_aitoken_collector_get_hermes_model_tokens(XRGAITokenCollector *collector);
const gchar* xrg_aitoken_collector_get_hermes_model(XRGAITokenCollector *collector);

/* Cost tracking getters */
gdouble xrg_aitoken_collector_get_total_cost(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_session_cost(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_cost_rate(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_claude_cost(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_codex_cost(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_gemini_cost(XRGAITokenCollector *collector);
gdouble xrg_aitoken_collector_get_hermes_cost(XRGAITokenCollector *collector);

/* Cap usage getters (returns percentage 0.0-1.0+) */
gdouble xrg_aitoken_collector_get_claude_cap_usage(XRGAITokenCollector *collector, guint64 cap);
gdouble xrg_aitoken_collector_get_codex_cap_usage(XRGAITokenCollector *collector, guint64 cap);
gdouble xrg_aitoken_collector_get_gemini_cap_usage(XRGAITokenCollector *collector, guint64 cap);

/* Alert state */
gboolean xrg_aitoken_collector_has_alert(XRGAITokenCollector *collector);
const gchar* xrg_aitoken_collector_get_alert_message(XRGAITokenCollector *collector);
void xrg_aitoken_collector_clear_alert(XRGAITokenCollector *collector);

/* Cost calculation - call with preferences to update costs */
struct _XRGPreferences;  /* Forward declaration */
void xrg_aitoken_collector_update_costs(XRGAITokenCollector *collector,
                                        struct _XRGPreferences *prefs);

#endif /* XRG_AITOKEN_COLLECTOR_H */
