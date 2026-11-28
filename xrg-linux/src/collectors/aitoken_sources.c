#include "aitoken_sources.h"
#include "aitoken_pricing.h"

#include <glib/gstdio.h>
#include <json-glib/json-glib.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef enum { JOURNAL_CLAUDE, JOURNAL_CODEX, JOURNAL_GEMINI } Journal;

typedef struct {
    Journal kind;
    ModelTokens high_water;
    dev_t device;
    ino_t inode;
    off_t offset;
    guint64 cumulative;
    gint64 modified;
    gchar *model, *gemini_session;
    GHashTable *models;
} FileCursor;

typedef struct {
    GHashTable *models;
    gdouble cost;
    guint64 total;
    dev_t device;
    ino_t inode;
} HermesDB;

struct _XRGTokenSources {
    GHashTable *files, *responses, *models, *sessions;
    GHashTable *threads, *hermes;
    gchar *codex_db, *current_session, *current_model;
    GHashTable *codex_models, *gemini_models, *gemini_receipts;
    gint64 last_scan, latest_claude, last_db_read, last_schema_check;
    ModelTokens claude;
    guint64 legacy_codex, gemini, ollama, live[RATE_COUNT];
    gboolean ollama_ready;
    GStatBuf ollama_identity, codex_identity;
    XRGReceiptCost scan_cost;
};

static GHashTable *new_table(GDestroyNotify free_value) {
    return g_hash_table_new_full(g_str_hash, g_str_equal, g_free, free_value);
}

static ModelTokens *tokens_for(GHashTable *table, const gchar *key) {
    ModelTokens *tokens = g_hash_table_lookup(table, key);
    if (!tokens) {
        tokens = g_new0(ModelTokens, 1);
        g_hash_table_insert(table, g_strdup(key), tokens);
    }
    return tokens;
}

static void add_tokens(ModelTokens *to, guint64 input, guint64 output) {
    to->input_tokens += input;
    to->output_tokens += output;
}

static void merge_models(GHashTable *into, GHashTable *from) {
    GHashTableIter it;
    gpointer key, value;
    g_hash_table_iter_init(&it, from);
    while (g_hash_table_iter_next(&it, &key, &value)) {
        ModelTokens *mt = value;
        add_tokens(tokens_for(into, key), mt->input_tokens, mt->output_tokens);
    }
}

static void free_cursor(gpointer value) {
    FileCursor *cursor = value;
    g_free(cursor->model);
    g_clear_pointer(&cursor->models, g_hash_table_unref);
    g_free(cursor->gemini_session);
    g_free(cursor);
}

static void free_hermes(gpointer value) {
    HermesDB *db = value;
    g_hash_table_unref(db->models);
    g_free(db);
}

XRGTokenSources *xrg_token_sources_new(void) {
    XRGTokenSources *s = g_new0(XRGTokenSources, 1);
    s->files = new_table(free_cursor);
    s->codex_models = new_table(g_free);
    s->gemini_models = new_table(g_free);
    s->gemini_receipts = new_table(g_free);
    s->responses = new_table(g_free);
    s->models = new_table(g_free);
    s->sessions = new_table(g_free);
    s->hermes = new_table(free_hermes);
    return s;
}

void xrg_token_sources_free(XRGTokenSources *s) {
    g_hash_table_unref(s->files);
    g_hash_table_unref(s->codex_models);
    g_hash_table_unref(s->gemini_models);
    g_hash_table_unref(s->gemini_receipts);
    g_hash_table_unref(s->responses);
    g_hash_table_unref(s->models);
    g_hash_table_unref(s->sessions);
    g_hash_table_unref(s->hermes);
    g_clear_pointer(&s->threads, g_hash_table_unref);
    g_free(s->codex_db);
    g_free(s->current_session);
    g_free(s->current_model);
    g_free(s);
}

void xrg_token_stats_clear(AITokenStats *stats) {
    g_free(stats->source_path);
    g_free(stats->current_model);
    g_free(stats->hermes_model);
    g_clear_pointer(&stats->model_tokens, g_hash_table_unref);
    g_clear_pointer(&stats->claude_models, g_hash_table_unref);
    g_clear_pointer(&stats->hermes_model_tokens, g_hash_table_unref);
    *stats = (AITokenStats){0};
}

static JsonObject *object(JsonObject *parent, const char *name) {
    JsonNode *node = parent ? json_object_get_member(parent, name) : NULL;
    return node && JSON_NODE_HOLDS_OBJECT(node) ? json_node_get_object(node) : NULL;
}

static const char *string_member(JsonObject *obj, const char *name) {
    JsonNode *node = obj ? json_object_get_member(obj, name) : NULL;
    return node && json_node_get_value_type(node) == G_TYPE_STRING ? json_node_get_string(node) : NULL;
}

static guint64 number(JsonObject *obj, const char *name) {
    JsonNode *node = obj ? json_object_get_member(obj, name) : NULL;
    return node && json_node_get_value_type(node) == G_TYPE_INT64 ? MAX(0, json_node_get_int(node)) : 0;
}

static JsonObject *parsed_object(JsonParser *parser, const char *line, size_t size) {
    if (!json_parser_load_from_data(parser, line, size, NULL))
        return NULL;
    JsonNode *node = json_parser_get_root(parser);
    return node && JSON_NODE_HOLDS_OBJECT(node) ? json_node_get_object(node) : NULL;
}

static gint64 row_time(JsonObject *row) {
    const char *stamp = string_member(row, "timestamp");
    g_autoptr(GDateTime) dt = stamp ? g_date_time_new_from_iso8601(stamp, NULL) : NULL;
    return dt ? g_date_time_to_unix(dt) * G_USEC_PER_SEC + g_date_time_get_microsecond(dt) : 0;
}

static guint64 advance(guint64 current, guint64 previous) {
    return current > previous ? current - previous : 0;
}

static void claude_row(XRGTokenSources *s, JsonObject *row, const gchar *path, off_t position,
                       gboolean continuing, gboolean revisiting) {
    JsonObject *message = object(row, "message");
    JsonObject *usage = object(message, "usage");
    if (!usage || g_strcmp0(string_member(row, "type"), "assistant"))
        return;
    const char *id = string_member(message, "id");
    const char *request = string_member(row, "requestId");
    const char *uuid = string_member(row, "uuid");
    g_autofree gchar *key = id     ? g_strdup_printf("%s/%s", request ? request : "", id)
                            : uuid ? g_strdup(uuid)
                                   : g_strdup_printf("%s:%" G_GINT64_FORMAT, path, (gint64)position);
    gboolean tracked_revision = revisiting && g_hash_table_contains(s->responses, key);
    ModelTokens *response = tokens_for(s->responses, key);
    guint64 input = advance(number(usage, "input_tokens") + number(usage, "cache_read_input_tokens") +
                                number(usage, "cache_creation_input_tokens"),
                            response->input_tokens);
    guint64 output = advance(number(usage, "output_tokens"), response->output_tokens);
    if (!input && !output)
        return;
    add_tokens(response, input, output);
    add_tokens(&s->claude, input, output);
    const char *model = string_member(message, "model");
    const char *session = string_member(row, "sessionId");
    if (model)
        add_tokens(tokens_for(s->models, model), input, output);
    if (session)
        add_tokens(tokens_for(s->sessions, session), input, output);
    gint64 stamp = row_time(row);
    if (stamp >= s->latest_claude) {
        s->latest_claude = stamp;
        if (session) {
            g_free(s->current_session);
            s->current_session = g_strdup(session);
        }
        if (model) {
            g_free(s->current_model);
            s->current_model = g_strdup(model);
        }
    }
    if (s->last_scan && (continuing || tracked_revision ||
                         (stamp >= s->last_scan && stamp <= g_get_real_time() + G_USEC_PER_SEC))) {
        s->live[RATE_INPUT] += input;
        s->live[RATE_OUTPUT] += output;
        double input_price, output_price;
        if (get_model_pricing(model, &input_price, &output_price))
            s->scan_cost.claude_known_usd += calculate_token_cost(input, output, input_price, output_price);
        else
            add_tokens(&s->scan_cost.claude_unpriced, input, output);
    }
}

typedef struct {
    guint64 input, output, total;
} GeminiReceipt;

/* Identified messages contribute to the shared session/message index. Return the
   remaining anonymous tokens to the caller for per-file accounting. */
static guint64 gemini_tokens(XRGTokenSources *s, JsonObject *row, FileCursor *cursor, const char *path,
                             gboolean live, gboolean revisiting) {
    JsonObject *usage = object(row, "tokens");
    if (!usage)
        return 0;
    guint64 input = number(usage, "input"), output = number(usage, "output");
    guint64 total = number(usage, "total");
    if (!total)
        total = input + output;
    const char *id = string_member(row, "id");
    const char *model = string_member(row, "model");
    if (id && *id) {
        /* Gemini appends the same message again when tool calls are attached.
           Revisions may grow the receipt; attribute only the increase. */
        const char *session = cursor->gemini_session ? cursor->gemini_session : path;
        g_autofree gchar *key = g_strdup_printf("%zu:%s%s", strlen(session), session, id);
        GeminiReceipt *previous = g_hash_table_lookup(s->gemini_receipts, key);
        if (previous && revisiting && s->last_scan)
            live = TRUE;
        if (!previous) {
            previous = g_new0(GeminiReceipt, 1);
            g_hash_table_insert(s->gemini_receipts, g_steal_pointer(&key), previous);
        }
        input = advance(input, previous->input);
        output = advance(output, previous->output);
        total = advance(total, previous->total);
        previous->input += input;
        previous->output += output;
        previous->total += total;
        if (model)
            add_tokens(tokens_for(s->gemini_models, model), input, output);
        s->gemini += total;
        if (live)
            s->live[RATE_GEMINI] += total;
        return 0;
    }
    if (model)
        add_tokens(tokens_for(cursor->models, model), input, output);
    return total;
}

static void read_file(XRGTokenSources *s, Journal kind, const char *path, const GStatBuf *st) {
    FileCursor *cursor = g_hash_table_lookup(s->files, path);
    gboolean same = cursor && cursor->inode == st->st_ino && cursor->device == st->st_dev;
    gint64 modified = (gint64)st->st_mtim.tv_sec * G_USEC_PER_SEC + st->st_mtim.tv_nsec / 1000;
    if (same && cursor->offset == st->st_size && cursor->modified == modified)
        return;
    if (!cursor) {
        cursor = g_new0(FileCursor, 1);
        cursor->kind = kind;
        g_hash_table_insert(s->files, g_strdup(path), cursor);
    }
    gboolean jsonl = g_str_has_suffix(path, ".jsonl");
    guint64 previous_file_tokens = cursor->cumulative;
    gboolean continuing = same && st->st_size > cursor->offset;
    gboolean codex_revision = kind == JOURNAL_CODEX && same && !continuing;
    if (!continuing) {
        cursor->offset = 0;
        if (kind == JOURNAL_CODEX) {
            s->legacy_codex -= cursor->cumulative;
            cursor->cumulative = 0;
            cursor->high_water = (ModelTokens){0};
            g_clear_pointer(&cursor->model, g_free);
            if (cursor->models)
                g_hash_table_remove_all(cursor->models);
        }
        if (kind == JOURNAL_GEMINI && jsonl) {
            s->gemini -= cursor->cumulative;
            cursor->cumulative = 0;
            g_clear_pointer(&cursor->gemini_session, g_free);
            if (cursor->models)
                g_hash_table_remove_all(cursor->models);
        }
    }
    if (kind != JOURNAL_CLAUDE && !cursor->models)
        cursor->models = new_table(g_free);
    cursor->inode = st->st_ino;
    cursor->device = st->st_dev;
    cursor->modified = modified;
    g_autoptr(JsonParser) parser = json_parser_new();
    if (kind == JOURNAL_GEMINI && g_str_has_suffix(path, ".json")) {
        if (!json_parser_load_from_file(parser, path, NULL))
            return;
        JsonNode *root = json_parser_get_root(parser);
        if (!root || !JSON_NODE_HOLDS_OBJECT(root))
            return;
        JsonNode *messages = json_object_get_member(json_node_get_object(root), "messages");
        if (!messages || !JSON_NODE_HOLDS_ARRAY(messages))
            return;
        JsonArray *array = json_node_get_array(messages);
        guint64 total = 0, recent = 0;
        g_free(cursor->gemini_session);
        cursor->gemini_session = g_strdup(string_member(json_node_get_object(root), "sessionId"));
        g_hash_table_remove_all(cursor->models);
        for (guint i = 0; i < json_array_get_length(array); i++) {
            JsonNode *node = json_array_get_element(array, i);
            if (!JSON_NODE_HOLDS_OBJECT(node))
                continue;
            JsonObject *row = json_node_get_object(node);
            gboolean fresh = row_time(row) >= s->last_scan;
            guint64 tokens = gemini_tokens(s, row, cursor, path, s->last_scan && (same || fresh), same);
            total += tokens;
            if (row_time(row) >= s->last_scan)
                recent += tokens;
        }
        guint64 delta = advance(total, cursor->cumulative);
        s->gemini = s->gemini - cursor->cumulative + total;
        if (s->last_scan)
            s->live[RATE_GEMINI] += same ? delta : MIN(recent, delta);
        cursor->cumulative = total;
        cursor->offset = st->st_size;
        return;
    }
    FILE *file = g_fopen(path, "r");
    if (!file)
        return;
    if (fseeko(file, cursor->offset, SEEK_SET)) {
        fclose(file);
        return;
    }
    char *line = NULL;
    size_t capacity = 0;
    ssize_t n;
    while ((n = getline(&line, &capacity, file)) > 0) {
        if (line[n - 1] != '\n')
            break; /* Consume a writer's unfinished line next time. */
        off_t start = cursor->offset;
        cursor->offset += n;
        if (kind == JOURNAL_CLAUDE && !strstr(line, "\"usage\""))
            continue;
        if (kind == JOURNAL_CODEX && !strstr(line, "\"total_token_usage\"") &&
            !strstr(line, "\"thread_token_usage\"") && !strstr(line, "\"turn_context\""))
            continue;
        if (kind == JOURNAL_GEMINI && !strstr(line, "\"tokens\"") && !strstr(line, "\"sessionId\""))
            continue;
        JsonObject *row = parsed_object(parser, line, n);
        if (!row)
            continue;
        if (kind == JOURNAL_CLAUDE) {
            claude_row(s, row, path, start, continuing, same);
            continue;
        }
        gboolean live = s->last_scan && (continuing || row_time(row) >= s->last_scan);
        if (kind == JOURNAL_GEMINI) {
            const char *session = string_member(row, "sessionId");
            if (session && !cursor->gemini_session)
                cursor->gemini_session = g_strdup(session);
            guint64 tokens = gemini_tokens(s, row, cursor, path, live, same);
            s->gemini += tokens;
            cursor->cumulative += tokens;
            if (live)
                s->live[RATE_GEMINI] += tokens;
        } else {
            JsonObject *payload = object(row, "payload");
            if (!g_strcmp0(string_member(row, "type"), "turn_context")) {
                const char *model = string_member(payload, "model");
                if (model) {
                    g_free(cursor->model);
                    cursor->model = g_strdup(model);
                }
                continue;
            }
            JsonObject *info = object(payload, "info");
            JsonObject *usage = object(payload, "thread_token_usage");
            if (!usage)
                usage = object(info, "total_token_usage");
            guint64 total = number(usage, "total_tokens");
            if (!total)
                total = number(usage, "input_tokens") + number(usage, "output_tokens");
            guint64 delta = advance(total, cursor->cumulative);
            s->legacy_codex += delta;
            guint64 input_delta = advance(number(usage, "input_tokens"), cursor->high_water.input_tokens);
            guint64 output_delta = advance(number(usage, "output_tokens"), cursor->high_water.output_tokens);
            if (cursor->model)
                add_tokens(tokens_for(cursor->models, cursor->model), input_delta, output_delta);
            add_tokens(&cursor->high_water, input_delta, output_delta);
            if (live && !codex_revision) {
                JsonObject *turn = object(payload, "usage");
                if (!turn)
                    turn = object(info, "last_token_usage");
                s->live[RATE_CODEX] += cursor->cumulative ? delta : MIN(delta, number(turn, "total_tokens"));
            }
            cursor->cumulative = MAX(cursor->cumulative, total);
        }
    }
    if (codex_revision && s->last_scan)
        s->live[RATE_CODEX] += advance(cursor->cumulative, previous_file_tokens);
    free(line);
    fclose(file);
}

static gboolean personal(const char *name) {
    g_autofree char *lower = g_ascii_strdown(name, -1);
    return !strstr(lower, "cfgi");
}

static void scan_tree(XRGTokenSources *s, Journal kind, const char *dir, guint depth) {
    if (depth > 12)
        return;
    g_autoptr(GDir) entries = g_dir_open(dir, 0, NULL);
    if (!entries)
        return;
    const char *name;
    while ((name = g_dir_read_name(entries))) {
        if (*name == '.' || !personal(name))
            continue;
        g_autofree gchar *path = g_build_filename(dir, name, NULL);
        GStatBuf st;
        if (g_lstat(path, &st))
            continue;
        if (S_ISDIR(st.st_mode))
            scan_tree(s, kind, path, depth + 1);
        if (!S_ISREG(st.st_mode))
            continue;
        gboolean jsonl = g_str_has_suffix(name, ".jsonl");
        if ((kind == JOURNAL_CLAUDE && jsonl) ||
            (kind == JOURNAL_CODEX && jsonl && g_str_has_prefix(name, "rollout-")) ||
            (kind == JOURNAL_GEMINI && g_str_has_suffix(dir, "/chats") &&
             g_str_has_prefix(name, "session-") && (jsonl || g_str_has_suffix(name, ".json"))))
            read_file(s, kind, path, &st);
    }
}

typedef struct {
    guint64 tokens, pending_birth;
    gint64 birth_watermark;
} CodexThread;

static gboolean new_thread_tokens(const char *path, const char *root, const char *thread, guint64 limit,
                                  gint64 birth_watermark, guint64 *owned) {
    if (!path || !*path)
        return FALSE;
    if (!g_path_is_absolute(path) || !personal(path) || !g_str_has_prefix(path, root) ||
        path[strlen(root)] != G_DIR_SEPARATOR || strstr(path, "/../"))
        return TRUE;
    GStatBuf st;
    if (g_stat(path, &st))
        return FALSE;
    if (!S_ISREG(st.st_mode))
        return TRUE;
    FILE *file = g_fopen(path, "r");
    if (!file)
        return FALSE;
    gboolean identified = FALSE;
    g_autoptr(JsonParser) parser = json_parser_new();
    g_autoptr(GHashTable) seen = new_table(NULL);
    gchar *line = NULL;
    size_t size = 0;
    ssize_t n;
    guint64 result = 0;
    while (result < limit && (n = getline(&line, &size, file)) > 0) {
        if (line[n - 1] != '\n')
            break;
        if (!strstr(line, "\"session_meta\"") && !strstr(line, "\"token_usage_record\""))
            continue;
        JsonObject *row = parsed_object(parser, line, n);
        JsonObject *payload = object(row, "payload");
        const char *type = string_member(row, "type");
        if (!g_strcmp0(type, "session_meta") && !g_strcmp0(thread, string_member(payload, "id")))
            identified = TRUE;
        if (!g_strcmp0(type, "session_meta") && !g_strcmp0(thread, string_member(payload, "id")) &&
            !string_member(payload, "forked_from_id") && !string_member(payload, "parent_thread_id")) {
            result = limit;
            break;
        }
        if (g_strcmp0(type, "token_usage_record") || g_strcmp0(thread, string_member(payload, "thread_id")))
            continue;
        /* A delayed rollout can already contain receipts for later counter
           increments that the SQLite reader measured independently. */
        guint64 cumulative = number(object(payload, "thread_token_usage"), "total_tokens");
        if (cumulative > limit || (!cumulative && row_time(row) > birth_watermark))
            continue;
        const char *id = string_member(payload, "response_id");
        if (id && g_hash_table_add(seen, g_strdup(id)))
            result += number(object(payload, "usage"), "total_tokens");
    }
    gboolean complete = !ferror(file) && (identified || result > 0);
    free(line);
    fclose(file);
    *owned = complete ? MIN(result, limit) : 0;
    return complete;
}

static const char *thread_query =
    "SELECT id,tokens_used,created_at,rollout_path FROM threads WHERE instr(lower(cwd),'cfgi')=0";

static char *find_codex_db(const char *dir, const char *selected) {
    g_autoptr(GDir) files = g_dir_open(dir, 0, NULL);
    if (!files)
        return g_strdup(selected);
    const char *name;
    gint best = -1;
    char *found = NULL;
    while ((name = g_dir_read_name(files))) {
        int version, length = 0;
        if (sscanf(name, "state_%d.sqlite%n", &version, &length) != 1 || !length || name[length] ||
            version <= best)
            continue;
        g_autofree char *path = g_build_filename(dir, name, NULL);
        sqlite3 *db = NULL;
        sqlite3_stmt *stmt = NULL;
        /* A locked or busy database that was already validated remains selected. */
        if (!g_strcmp0(selected, path) ||
            (sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK &&
             sqlite3_prepare_v2(db, thread_query, -1, &stmt, NULL) == SQLITE_OK)) {
            best = version;
            g_free(found);
            found = g_strdup(path);
        }
        sqlite3_finalize(stmt);
        sqlite3_close(db);
    }
    return found;
}

static guint64 read_threads(XRGTokenSources *s, const char *sessions) {
    gint64 watermark = g_get_real_time(); /* SQLite may pin its WAL snapshot on the first step. */
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    GStatBuf identity;
    gboolean have_identity = g_stat(s->codex_db, &identity) == 0;
    gboolean same_snapshot = have_identity && s->threads && s->codex_identity.st_dev == identity.st_dev &&
                             s->codex_identity.st_ino == identity.st_ino;
    int rc = sqlite3_open_v2(s->codex_db, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc == SQLITE_OK) {
        const char *with_model = "SELECT id,tokens_used,created_at,rollout_path,model FROM threads WHERE "
                                 "instr(lower(cwd),'cfgi')=0";
        if (sqlite3_prepare_v2(db, with_model, -1, &stmt, NULL) != SQLITE_OK)
            rc = sqlite3_prepare_v2(db, thread_query, -1, &stmt, NULL);
    }
    g_autoptr(GHashTable) models = new_table(g_free);
    g_autoptr(GHashTable) next = new_table(g_free);
    guint64 increase = 0;
    if (rc == SQLITE_OK)
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            const char *id = (const char *)sqlite3_column_text(stmt, 0);
            if (!id)
                continue;
            guint64 value = MAX(0, sqlite3_column_int64(stmt, 1));
            if (sqlite3_column_count(stmt) > 4) {
                const char *model = (const char *)sqlite3_column_text(stmt, 4);
                /* SQLite stores only a total. Keep the breakdown out of Claude pricing. */
                if (model)
                    add_tokens(tokens_for(models, model), value, 0);
            }
            CodexThread *prior = same_snapshot ? g_hash_table_lookup(s->threads, id) : NULL;
            CodexThread *entry = g_new0(CodexThread, 1);
            entry->tokens = value;
            if (prior) {
                increase += advance(value, prior->tokens);
                entry->pending_birth = MIN(prior->pending_birth, value);
                entry->birth_watermark = prior->birth_watermark;
            } else if (same_snapshot && value &&
                       sqlite3_column_int64(stmt, 2) >= s->last_db_read / G_USEC_PER_SEC) {
                entry->pending_birth = value;
                entry->birth_watermark = watermark;
            }
            if (entry->pending_birth) {
                const char *path = (const char *)sqlite3_column_text(stmt, 3);
                guint64 owned = 0;
                if (new_thread_tokens(path, sessions, id, entry->pending_birth, entry->birth_watermark,
                                      &owned)) {
                    increase += owned;
                    entry->pending_birth = 0;
                }
            }
            g_hash_table_insert(next, g_strdup(id), entry);
        }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    if (rc == SQLITE_DONE) {
        s->live[RATE_CODEX] += increase;
        g_clear_pointer(&s->threads, g_hash_table_unref);
        s->threads = g_steal_pointer(&next);
        g_hash_table_unref(s->codex_models);
        s->codex_models = g_steal_pointer(&models);
        s->last_db_read = watermark;
        if (have_identity)
            s->codex_identity = identity;
    }
    guint64 total = 0;
    if (s->threads) {
        GHashTableIter it;
        gpointer value;
        g_hash_table_iter_init(&it, s->threads);
        while (g_hash_table_iter_next(&it, NULL, &value))
            total += ((CodexThread *)value)->tokens;
    }
    return total;
}

static HermesDB *read_hermes_db(const char *path) {
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT model,SUM(COALESCE(input_tokens,0)),SUM(COALESCE(output_tokens,0)),"
                      "SUM(COALESCE(actual_cost_usd,estimated_cost_usd,0)) FROM sessions "
                      "WHERE model IS NOT NULL AND model!='' GROUP BY model";
    int rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc == SQLITE_OK)
        rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    HermesDB *result = g_new0(HermesDB, 1);
    result->models = new_table(g_free);
    if (rc == SQLITE_OK)
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            const char *name = (const char *)sqlite3_column_text(stmt, 0);
            guint64 input = MAX(0, sqlite3_column_int64(stmt, 1));
            guint64 output = MAX(0, sqlite3_column_int64(stmt, 2));
            add_tokens(tokens_for(result->models, name), input, output);
            result->cost += sqlite3_column_double(stmt, 3);
            result->total += input + output;
        }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    if (rc == SQLITE_DONE)
        return result;
    free_hermes(result);
    return NULL;
}

static void add_hermes(XRGTokenSources *s, AITokenStats *stats, const char *path) {
    HermesDB *prior = g_hash_table_lookup(s->hermes, path);
    GStatBuf identity;
    HermesDB *db = g_stat(path, &identity) == 0 ? read_hermes_db(path) : NULL;
    if (db) {
        db->device = identity.st_dev;
        db->inode = identity.st_ino;
        if (prior && db->device == prior->device && db->inode == prior->inode && db->total > prior->total) {
            s->live[RATE_HERMES] += db->total - prior->total;
            s->scan_cost.hermes_usd += MAX(0.0, db->cost - prior->cost);
        }
        g_hash_table_replace(s->hermes, g_strdup(path), db);
    } else {
        db = prior;
    }
    if (!db)
        return;
    stats->hermes_cost_usd += db->cost;
    stats->hermes_tokens += db->total;
    GHashTableIter it;
    gpointer key, value;
    g_hash_table_iter_init(&it, db->models);
    while (g_hash_table_iter_next(&it, &key, &value)) {
        ModelTokens *model = value;
        add_tokens(tokens_for(stats->hermes_model_tokens, key), model->input_tokens, model->output_tokens);
        stats->hermes_input_tokens += model->input_tokens;
        stats->hermes_output_tokens += model->output_tokens;
    }
}

static void read_ollama(XRGTokenSources *s) {
    g_autofree char *cache =
        g_build_filename(g_get_user_cache_dir(), "herdr-control", "local-model-usage.sqlite3", NULL);
    g_autofree char *shared = g_build_filename(g_get_home_dir(), "Library", "Caches", "herdr-control",
                                               "local-model-usage.sqlite3", NULL);
    const char *path = g_file_test(cache, G_FILE_TEST_IS_REGULAR) ? cache : shared;
    GStatBuf identity;
    if (g_stat(path, &identity) || !S_ISREG(identity.st_mode)) {
        s->ollama = 0;
        s->ollama_ready = FALSE;
        return;
    }
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc == SQLITE_OK)
        rc = sqlite3_prepare_v2(db, "SELECT input_tokens,output_tokens FROM codex_usage WHERE id=1", -1,
                                &stmt, NULL);
    if (rc == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) {
        guint64 current =
            MAX(0, sqlite3_column_int64(stmt, 0)) + (guint64)MAX(0, sqlite3_column_int64(stmt, 1));
        if (s->ollama_ready && identity.st_dev == s->ollama_identity.st_dev &&
            identity.st_ino == s->ollama_identity.st_ino)
            s->live[RATE_OLLAMA] += advance(current, s->ollama);
        s->ollama = current;
        s->ollama_ready = TRUE;
        s->ollama_identity = identity;
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

void xrg_token_sources_read(XRGTokenSources *s, const char *claude_path, const char *hermes_path,
                            gboolean auto_detect, AITokenStats *stats, guint64 live[RATE_COUNT]) {
    gint64 scan_start = g_get_real_time();
    s->scan_cost = (XRGReceiptCost){0};
    stats->model_tokens = new_table(g_free);
    stats->hermes_model_tokens = new_table(g_free);
    const char *home = g_get_home_dir();
    g_autofree char *detected = NULL;
    if (auto_detect && (!claude_path || !*claude_path)) {
        const char *paths[] = {".claude/projects", ".config/claude/projects", ".anthropic/projects"};
        for (guint i = 0; i < G_N_ELEMENTS(paths); i++) {
            detected = g_build_filename(home, paths[i], NULL);
            if (g_file_test(detected, G_FILE_TEST_IS_DIR))
                break;
            g_clear_pointer(&detected, g_free);
        }
        claude_path = detected;
    }
    if (claude_path && *claude_path) {
        scan_tree(s, JOURNAL_CLAUDE, claude_path, 0);
        stats->source_type = AITOKEN_SOURCE_JSONL;
        stats->source_path = g_strdup(claude_path);
    }
    stats->total_input_tokens = s->claude.input_tokens;
    stats->total_output_tokens = s->claude.output_tokens;
    stats->claude_tokens = s->claude.input_tokens + s->claude.output_tokens;
    stats->current_model = g_strdup(s->current_model);
    if (s->current_session) {
        ModelTokens *session = g_hash_table_lookup(s->sessions, s->current_session);
        stats->session_input_tokens = session->input_tokens;
        stats->session_output_tokens = session->output_tokens;
    }
    GHashTableIter it;
    gpointer key, value;
    stats->claude_models = new_table(g_free);
    merge_models(stats->claude_models, s->models);
    merge_models(stats->model_tokens, s->models);
    g_autofree char *codex_home = g_build_filename(home, ".codex", NULL);
    const char *root = g_getenv("CODEX_HOME");
    if (!root || !*root)
        root = codex_home;
    g_autofree char *sessions = g_build_filename(root, "sessions", NULL);
    if (!s->codex_db || !g_file_test(s->codex_db, G_FILE_TEST_IS_REGULAR) ||
        scan_start - s->last_schema_check >= 60 * G_USEC_PER_SEC) {
        const char *selected =
            s->codex_db && g_file_test(s->codex_db, G_FILE_TEST_IS_REGULAR) ? s->codex_db : NULL;
        g_autofree char *current = find_codex_db(root, selected);
        if (g_strcmp0(current, s->codex_db)) {
            g_free(s->codex_db);
            s->codex_db = g_steal_pointer(&current);
            g_clear_pointer(&s->threads, g_hash_table_unref);
            g_hash_table_remove_all(s->codex_models);
            s->last_db_read = 0;
        }
        s->last_schema_check = scan_start;
    }
    if (s->codex_db) {
        stats->codex_tokens = read_threads(s, sessions);
        if (stats->source_type == AITOKEN_SOURCE_NONE)
            stats->source_type = AITOKEN_SOURCE_SQLITE;
    } else {
        scan_tree(s, JOURNAL_CODEX, sessions, 0);
        stats->codex_tokens = s->legacy_codex;
    }
    g_autofree char *gemini = g_build_filename(home, ".gemini", "tmp", NULL);
    scan_tree(s, JOURNAL_GEMINI, gemini, 0);
    stats->gemini_tokens = s->gemini;
    merge_models(stats->model_tokens, s->gemini_models);
    merge_models(stats->model_tokens, s->codex_models);
    g_hash_table_iter_init(&it, s->files);
    while (g_hash_table_iter_next(&it, NULL, &value)) {
        FileCursor *cursor = value;
        if (cursor->models && (cursor->kind != JOURNAL_CODEX || !s->codex_db))
            merge_models(stats->model_tokens, cursor->models);
    }

    g_autofree char *hermes = g_build_filename(home, ".hermes", "state.db", NULL);
    gboolean explicit_hermes = hermes_path && *hermes_path;
    const char *default_db = explicit_hermes ? hermes_path : auto_detect ? hermes : NULL;
    if (default_db && g_file_test(default_db, G_FILE_TEST_IS_REGULAR))
        add_hermes(s, stats, default_db);
    if (auto_detect && !explicit_hermes) {
        g_autofree char *profiles = g_build_filename(home, ".hermes", "profiles", NULL);
        g_autoptr(GDir) dir = g_dir_open(profiles, 0, NULL);
        const char *name;
        while (dir && (name = g_dir_read_name(dir))) {
            if (!personal(name))
                continue;
            g_autofree char *path = g_build_filename(profiles, name, "state.db", NULL);
            if (g_file_test(path, G_FILE_TEST_IS_REGULAR))
                add_hermes(s, stats, path);
        }
    }
    guint64 top = 0;
    g_hash_table_iter_init(&it, stats->hermes_model_tokens);
    while (g_hash_table_iter_next(&it, &key, &value)) {
        ModelTokens *mt = value;
        if (mt->input_tokens + mt->output_tokens <= top)
            continue;
        top = mt->input_tokens + mt->output_tokens;
        g_free(stats->hermes_model);
        stats->hermes_model = g_strdup(key);
    }
    read_ollama(s);
    stats->ollama_tokens = s->ollama;
    stats->total_tokens = stats->claude_tokens + stats->codex_tokens + stats->gemini_tokens +
                          stats->hermes_tokens + stats->ollama_tokens;
    memcpy(live, s->live, sizeof(s->live));
    stats->live_cost = s->scan_cost;
    s->last_scan = scan_start;
}
