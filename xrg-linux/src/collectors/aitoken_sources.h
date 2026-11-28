#ifndef XRG_AITOKEN_SOURCES_H
#define XRG_AITOKEN_SOURCES_H

#include "aitoken_collector.h"

typedef struct _XRGTokenSources XRGTokenSources;
enum { RATE_INPUT, RATE_OUTPUT, RATE_CODEX, RATE_GEMINI, RATE_HERMES, RATE_OLLAMA, RATE_COUNT };

XRGTokenSources *xrg_token_sources_new(void);
void xrg_token_sources_free(XRGTokenSources *sources);
void xrg_token_sources_read(XRGTokenSources *sources, const char *claude_path, const char *hermes_path,
                            gboolean auto_detect, AITokenStats *stats, guint64 live[RATE_COUNT]);
void xrg_token_stats_clear(AITokenStats *stats);

#endif
