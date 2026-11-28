#include "collectors/aitoken_sources.h"
#include "core/preferences.h"
#include <glib/gstdio.h>
#include <sqlite3.h>
#include <string.h>
#include <fcntl.h>
#include <stdio.h>

static void execute(sqlite3 *db, const char *sql) {
    char *error = NULL;
    int rc = sqlite3_exec(db, sql, NULL, NULL, &error);
    if (rc != SQLITE_OK)
        g_error("SQL failed: %s", error);
    sqlite3_free(error);
}

static void write_file(const char *path, const char *data) {
    g_autofree char *dir = g_path_get_dirname(path);
    g_assert_cmpint(g_mkdir_with_parents(dir, 0700), ==, 0);
    g_assert_true(g_file_set_contents(path, data, -1, NULL));
}

static sqlite3 *open_db(const char *path) {
    g_autofree char *dir = g_path_get_dirname(path);
    g_assert_cmpint(g_mkdir_with_parents(dir, 0700), ==, 0);
    sqlite3 *db = NULL;
    g_assert_cmpint(sqlite3_open(path, &db), ==, SQLITE_OK);
    execute(db, "PRAGMA journal_mode=WAL");
    return db;
}

static sqlite3 *writer;
static const char *new_path;
static gboolean insert_during_scan, fail_last_row;

static void read_count(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    g_assert_cmpint(argc, ==, 2);
    const char *id = (const char *)sqlite3_value_text(argv[0]);
    if (insert_during_scan) {
        insert_during_scan = FALSE;
        gint64 created = g_get_real_time() / G_USEC_PER_SEC;
        sqlite3_stmt *stmt = NULL;
        g_assert_cmpint(sqlite3_prepare_v2(writer, "INSERT INTO data VALUES('born',40,?,?)", -1, &stmt, NULL),
                        ==, SQLITE_OK);
        sqlite3_bind_int64(stmt, 1, created);
        sqlite3_bind_text(stmt, 2, new_path, -1, SQLITE_TRANSIENT);
        g_assert_cmpint(sqlite3_step(stmt), ==, SQLITE_DONE);
        sqlite3_finalize(stmt);
        /* This WAL commit happened after the reader acquired its snapshot.
           Its second must precede the end-of-query timestamp. */
        while (g_get_real_time() / G_USEC_PER_SEC == created)
            g_usleep(1000);
    }
    if (fail_last_row && !strcmp(id, "tail"))
        sqlite3_result_error(ctx, "fixture read interrupted after the first row", -1);
    else
        sqlite3_result_int64(ctx, sqlite3_value_int64(argv[1]));
}

static int register_count(sqlite3 *db, char **error, const sqlite3_api_routines *api) {
    (void)error;
    (void)api;
    return sqlite3_create_function(db, "read_count", 2, SQLITE_UTF8 | SQLITE_INNOCUOUS, NULL, read_count,
                                   NULL, NULL);
}

static void snapshot(gboolean concurrent_birth) {
    g_autofree char *root = g_build_filename(g_get_home_dir(), ".codex", NULL);
    g_setenv("CODEX_HOME", root, TRUE);
    g_autofree char *path = g_build_filename(root, "state_5.sqlite", NULL);
    g_autofree char *rollout = g_build_filename(root, "sessions", "rollout-born.jsonl", NULL);
    write_file(rollout, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"born\"}}\n");
    new_path = rollout;
    g_assert_cmpint(sqlite3_auto_extension((void (*)(void))register_count), ==, SQLITE_OK);
    writer = open_db(path);
    execute(writer, "CREATE TABLE data(id TEXT,tokens INTEGER,created_at INTEGER,rollout_path TEXT);"
                    "INSERT INTO data VALUES('active',100,0,NULL),('tail',0,0,NULL);"
                    "CREATE VIEW threads AS SELECT id, read_count(id,tokens) AS tokens_used,created_at,"
                    "rollout_path,'/personal' AS cwd FROM data;");
    XRGTokenSources *s = xrg_token_sources_new();
    AITokenStats stats = {0};
    guint64 live[RATE_COUNT];
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 100);
    g_assert_cmpuint(live[RATE_CODEX], ==, 0);
    xrg_token_stats_clear(&stats);
    if (concurrent_birth)
        insert_during_scan = TRUE;
    else {
        execute(writer, "UPDATE data SET tokens=105 WHERE id='active'");
        fail_last_row = TRUE;
    }
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 100);
    g_assert_cmpuint(live[RATE_CODEX], ==, 0);
    xrg_token_stats_clear(&stats);
    if (!concurrent_birth) {
        fail_last_row = FALSE;
        execute(writer, "UPDATE data SET tokens=110 WHERE id='active'");
    }
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, concurrent_birth ? 140 : 110);
    g_assert_cmpuint(live[RATE_CODEX], ==, concurrent_birth ? 40 : 10);
    xrg_token_stats_clear(&stats);
    xrg_token_sources_free(s);
    sqlite3_close(writer);
    sqlite3_cancel_auto_extension((void (*)(void))register_count);
}

static void test_watermark(void) { snapshot(TRUE); }
static void test_read_failure(void) { snapshot(FALSE); }

static void test_delayed_rollout(gconstpointer forked) {
    g_autofree char *root = g_build_filename(g_get_home_dir(), ".codex", NULL);
    g_setenv("CODEX_HOME", root, TRUE);
    g_autofree char *path = g_build_filename(root, "state_5.sqlite", NULL);
    g_autofree char *rollout = g_build_filename(root, "sessions", "rollout-born.jsonl", NULL);
    sqlite3 *db = open_db(path);
    execute(
        db,
        "CREATE TABLE threads(id TEXT,tokens_used INTEGER,created_at INTEGER,rollout_path TEXT,cwd TEXT)");
    XRGTokenSources *s = xrg_token_sources_new();
    AITokenStats stats = {0};
    guint64 live[RATE_COUNT];
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    xrg_token_stats_clear(&stats);
    sqlite3_stmt *stmt = NULL;
    g_assert_cmpint(sqlite3_prepare_v2(db, "INSERT INTO threads VALUES('born',400,unixepoch(),?,'/personal')",
                                       -1, &stmt, NULL),
                    ==, SQLITE_OK);
    sqlite3_bind_text(stmt, 1, rollout, -1, SQLITE_STATIC);
    g_assert_cmpint(sqlite3_step(stmt), ==, SQLITE_DONE);
    sqlite3_finalize(stmt);
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 400);
    g_assert_cmpuint(live[RATE_CODEX], ==, 0);
    xrg_token_stats_clear(&stats);
    execute(db, "UPDATE threads SET tokens_used=450");
    if (forked)
        write_file(
            rollout,
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"born\",\"forked_from_id\":\"parent\"}}\n"
            "{\"type\":\"token_usage_record\",\"payload\":{\"thread_id\":\"born\",\"response_id\":\"old\","
            "\"usage\":{\"total_tokens\":4},\"thread_token_usage\":{\"total_tokens\":400}}}\n"
            "{\"type\":\"token_usage_record\",\"payload\":{\"thread_id\":\"born\",\"response_id\":\"later\","
            "\"usage\":{\"total_tokens\":50},\"thread_token_usage\":{\"total_tokens\":450}}}\n");
    else
        write_file(rollout, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"born\"}}\n");
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(live[RATE_CODEX], ==, forked ? 54 : 450);
    xrg_token_stats_clear(&stats);
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(live[RATE_CODEX], ==, forked ? 54 : 450);
    xrg_token_stats_clear(&stats);
    sqlite3_close(db);
    xrg_token_sources_free(s);
}

static void test_late_herdr_store(void) {
    XRGTokenSources *s = xrg_token_sources_new();
    AITokenStats stats = {0};
    guint64 live[RATE_COUNT];
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    xrg_token_stats_clear(&stats);
    g_autofree char *path =
        g_build_filename(g_get_user_cache_dir(), "herdr-control", "local-model-usage.sqlite3", NULL);
    sqlite3 *db = open_db(path);
    execute(db, "CREATE TABLE codex_usage(id INTEGER PRIMARY KEY,input_tokens INTEGER,output_tokens INTEGER);"
                "INSERT INTO codex_usage VALUES (1,100,10)");
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.ollama_tokens, ==, 110);
    g_assert_cmpuint(live[RATE_OLLAMA], ==, 0);
    xrg_token_stats_clear(&stats);
    execute(db, "UPDATE codex_usage SET output_tokens=11");
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(live[RATE_OLLAMA], ==, 1);
    xrg_token_stats_clear(&stats);
    xrg_token_sources_free(s);
    sqlite3_close(db);
}

static void test_rollout_revisions(void) {
    g_autofree char *root = g_build_filename(g_get_home_dir(), ".codex", NULL);
    g_setenv("CODEX_HOME", root, TRUE);
    g_autofree char *journal = g_build_filename(root, "sessions", "rollout-test.jsonl", NULL);
    const char *models =
        "{\"type\":\"turn_context\",\"payload\":{\"model\":\"a\"}}\n"
        "{\"payload\":{\"thread_token_usage\":{\"input_tokens\":90,\"output_tokens\":10}}}\n"
        "{\"type\":\"turn_context\",\"payload\":{\"model\":\"b\"}}\n"
        "{\"payload\":{\"thread_token_usage\":{\"input_tokens\":130,\"output_tokens\":20}}}\n"
        "{\"payload\":{\"thread_token_usage\":{\"input_tokens\":130,\"output_tokens\":20}}}\n";
    write_file(journal, models);
    XRGTokenSources *s = xrg_token_sources_new();
    AITokenStats stats = {0};
    guint64 live[RATE_COUNT];
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 150);
    ModelTokens *model = g_hash_table_lookup(stats.model_tokens, "b");
    g_assert_nonnull(model);
    g_assert_cmpuint(model->input_tokens, ==, 40);
    g_assert_cmpuint(model->output_tokens, ==, 10);
    xrg_token_stats_clear(&stats);
    const char *replacement =
        "{\"type\":\"turn_context\",\"payload\":{\"model\":\"c\"}}\n"
        "{\"payload\":{\"thread_token_usage\":{\"input_tokens\":30,\"output_tokens\":2}}}\n";
    g_autofree char *moved = g_strconcat(journal, ".new", NULL);
    write_file(moved, replacement);
    g_assert_cmpint(g_rename(moved, journal), ==, 0);
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 32);
    g_assert_null(g_hash_table_lookup(stats.model_tokens, "a"));
    g_assert_nonnull(g_hash_table_lookup(stats.model_tokens, "c"));
    xrg_token_stats_clear(&stats);

    /* Same inode and byte size, with a changed counter and mtime. */
    FILE *edit = fopen(journal, "r+");
    g_assert_nonnull(edit);
    g_assert_cmpint(fseek(edit, strstr(replacement, "30") - replacement, SEEK_SET), ==, 0);
    g_assert_cmpint(fwrite("35", 1, 2, edit), ==, 2);
    fclose(edit);
    struct timespec times[] = {{.tv_sec = 1}, {.tv_sec = 2}};
    g_assert_cmpint(utimensat(AT_FDCWD, journal, times, 0), ==, 0);
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 37);
    g_assert_cmpuint(live[RATE_CODEX], ==, 5);
    xrg_token_stats_clear(&stats);
    g_autofree char *db_path = g_build_filename(root, "state_5.sqlite", NULL);
    sqlite3 *db = open_db(db_path);
    execute(db, "CREATE TABLE threads(id TEXT,tokens_used INTEGER,created_at INTEGER,rollout_path TEXT,cwd "
                "TEXT,model TEXT);"
                "INSERT INTO threads VALUES('persistent',37,0,NULL,'/personal','db-model')");
    xrg_token_sources_read(s, NULL, NULL, TRUE, &stats, live);
    g_assert_cmpuint(stats.codex_tokens, ==, 37);
    g_assert_null(g_hash_table_lookup(stats.model_tokens, "c"));
    g_assert_nonnull(g_hash_table_lookup(stats.model_tokens, "db-model"));
    xrg_token_stats_clear(&stats);
    sqlite3_close(db);
    xrg_token_sources_free(s);
}

static void test_live_cost(void) {
    g_autofree char *default_store = g_build_filename(g_get_home_dir(), ".hermes", "state.db", NULL);
    sqlite3 *hermes = open_db(default_store);
    const char *schema = "CREATE TABLE sessions(model TEXT,input_tokens INTEGER,output_tokens INTEGER,"
                         "actual_cost_usd REAL,estimated_cost_usd REAL);";
    execute(hermes, schema);
    execute(hermes, "INSERT INTO sessions VALUES ('first',10,0,0,0)");
    XRGAITokenCollector *collector = xrg_aitoken_collector_new(24);
    XRGPreferences prefs = {0};
    g_assert_false(xrg_aitoken_collector_is_ready(collector));
    xrg_aitoken_collector_update_sync(collector);
    g_assert_true(xrg_aitoken_collector_is_ready(collector));
    xrg_aitoken_collector_update_costs(collector, &prefs);
    g_assert_cmpfloat(collector->cost_rate_per_minute, ==, 0);
    execute(hermes, "UPDATE sessions SET input_tokens=11,actual_cost_usd=0.01");
    g_autofree char *profile =
        g_build_filename(g_get_home_dir(), ".hermes", "profiles", "imported", "state.db", NULL);
    sqlite3 *imported = open_db(profile);
    execute(imported, schema);
    execute(imported, "INSERT INTO sessions VALUES ('import',10000,0,99,0)");
    xrg_aitoken_collector_update_sync(collector);
    xrg_aitoken_collector_update_costs(collector, &prefs);
    g_assert_cmpfloat_with_epsilon(collector->total_cost_usd, 99.01, 0.00001);
    g_assert_cmpfloat_with_epsilon(collector->cost_rate_per_minute, 0.06, 0.00001);
    xrg_aitoken_collector_update_costs(collector, &prefs);
    g_assert_cmpfloat_with_epsilon(collector->cost_rate_per_minute, 0.06, 0.00001);
    g_autofree char *custom = g_build_filename(g_get_home_dir(), "chosen", "state.db", NULL);
    sqlite3 *chosen = open_db(custom);
    execute(chosen, schema);
    execute(chosen, "INSERT INTO sessions VALUES ('chosen',3000,0,8,0)");
    xrg_aitoken_collector_set_db_path(collector, custom);
    xrg_aitoken_collector_update_sync(collector);
    xrg_aitoken_collector_update_costs(collector, &prefs);
    g_assert_cmpuint(collector->stats.hermes_tokens, ==, 3000);
    g_assert_cmpfloat(collector->total_cost_usd, ==, 8.0);
    g_assert_cmpfloat(collector->cost_rate_per_minute, ==, 0.0);
    sqlite3_close(chosen);
    sqlite3_close(imported);
    sqlite3_close(hermes);
    xrg_aitoken_collector_free(collector);
}

int main(int argc, char **argv) {
    g_test_init(&argc, &argv, G_TEST_OPTION_ISOLATE_DIRS, NULL);
    g_test_add_func("/storage/codex/concurrent-birth", test_watermark);
    g_test_add_func("/storage/codex/failed-scan", test_read_failure);
    g_test_add_data_func("/storage/codex/delayed-rollout", NULL, test_delayed_rollout);
    g_test_add_data_func("/storage/codex/delayed-fork", GINT_TO_POINTER(1), test_delayed_rollout);
    g_test_add_func("/storage/codex/rollout-revisions", test_rollout_revisions);
    g_test_add_func("/storage/herdr/late-store", test_late_herdr_store);
    g_test_add_func("/storage/cost/zero-to-paid", test_live_cost);
    return g_test_run();
}
