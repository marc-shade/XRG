"""Exercise the released CLI's persistent collector against isolated local stores."""
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import time


def record(path, row, newline=True):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as file:
        file.write(json.dumps(row) + ("\n" if newline else ""))


def database(path, schema):
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path, isolation_level=None)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA wal_autocheckpoint=0")
    db.executescript(schema)
    return db


def claude(message, output):
    return {"type": "assistant", "sessionId": "test", "requestId": "request",
            "message": {"id": message, "model": "claude-test", "usage": {
                "input_tokens": 12, "cache_read_input_tokens": 3,
                "cache_creation_input_tokens": 2, "output_tokens": output}}}


def run(home):
    env = dict(os.environ, HOME=str(home), CODEX_HOME=str(home / ".codex"),
               XDG_CACHE_HOME=str(home / ".cache"))
    journal = home / ".claude/projects/project/session/subagents/agent.jsonl"
    record(journal, claude("original", 3))
    record(journal, claude("original", 3))
    record(home / ".claude/projects/CFGI/archive.jsonl", claude("excluded", 500))
    thread_files = home / ".codex/sessions/2026/01/01"
    db = database(home / ".codex/state_5.sqlite", """
        CREATE TABLE threads(id TEXT PRIMARY KEY,tokens_used INTEGER,cwd TEXT,created_at INTEGER,rollout_path TEXT);
        INSERT INTO threads VALUES ('running',100,'/personal',0,NULL),('excluded',6000,'/CFGI/project',0,NULL);
    """)
    hermes = database(home / ".hermes/profiles/test/state.db", """
        CREATE TABLE sessions(model TEXT,input_tokens INTEGER,output_tokens INTEGER,actual_cost_usd REAL,estimated_cost_usd REAL);
        INSERT INTO sessions VALUES ('test',5,5,0,0);
    """)
    ollama = database(home / ".cache/herdr-control/local-model-usage.sqlite3", """
        CREATE TABLE codex_usage(id INTEGER PRIMARY KEY,input_tokens INTEGER,output_tokens INTEGER);
        INSERT INTO codex_usage VALUES (1,60,5);
    """)
    gemini = home / ".gemini/tmp/project/chats/session-active.jsonl"
    first = {"id": "first", "type": "gemini", "model": "gemini-test", "tokens": {"input": 1, "output": 1, "total": 2}}
    record(gemini, {"kind":"session", "sessionId":"gemini-session"})
    record(gemini, first)
    record(gemini, dict(first, toolCalls=[]))
    legacy_gemini = home / ".gemini/tmp/copy/chats/session-older.json"
    legacy_gemini.parent.mkdir(parents=True)
    legacy_gemini.write_text(json.dumps({"sessionId":"gemini-session", "messages":[first, dict(first, toolCalls=[])]}))
    # A different session may independently use the same message ID.
    unrelated = legacy_gemini.with_name("session-other.json")
    unrelated.write_text(json.dumps({"sessionId":"different", "messages":[first]}))
    legacy = thread_files / "rollout-old.jsonl"
    record(legacy, {"type": "event_msg", "payload": {"type": "token_count", "info": {
        "total_token_usage": {"total_tokens": 300}}}})
    with subprocess.Popen([sys.argv[1], "-m", "aitoken", "--step", "-n", "5"], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        observations = []
        rate = None
        for line in process.stdout:
            if line.startswith("  Rate:"):
                rate = float(line.split()[1])
            if not line.startswith("  Provider totals:"):
                continue
            totals = tuple(int(v) for v in re.findall(r"=(\d+)", line))
            observations.append((rate, totals))
            if len(observations) == 1:
                assert (rate, totals) == (0.0, (20,100,4,65,10)), observations
                # One more output token on the same response. Ignore the repeated block
                # and the partial line even though they are visible in the same read.
                record(journal, claude("original", 4))
                record(journal, claude("original", 4))
                record(journal, claude("next", 1), newline=False)
            elif len(observations) == 2:
                assert (rate, totals) == (6.0, (21,100,4,65,10)), observations
                with journal.open("a") as file:
                    file.write("\n")
                record(gemini, dict(first, toolCalls=[]))
                next_message = dict(first, id="second", tokens={"total": 3})
                record(gemini, next_message)
                record(gemini, dict(next_message, toolCalls=[]))
                record(gemini, dict(next_message, tokens={"total": 4}, toolCalls=[]))
                hermes.execute("UPDATE sessions SET output_tokens=output_tokens+2")
                ollama.execute("UPDATE codex_usage SET output_tokens=output_tokens+3")
                db.execute("UPDATE threads SET tokens_used=tokens_used+5 WHERE id='running'")
                now = int(time.time())
                for thread, count, extra in [("new",7,{}), ("fork",1010,{"forked_from_id":"running"})]:
                    rollout = thread_files / f"rollout-{thread}.jsonl"
                    record(rollout, {"type":"session_meta","payload":{"id":thread, **extra}})
                    if thread == "fork":
                        for _ in range(2):
                            record(rollout, {"type":"token_usage_record","payload":{
                                "thread_id":thread, "response_id":"own","usage":{"total_tokens":1}}})
                    db.execute("INSERT INTO threads VALUES(?,?,?,?,?)",
                               (thread,count,"/personal",now,str(rollout)))
                db.execute("INSERT INTO threads VALUES('import',9000,'/personal',0,NULL)")
            elif len(observations) == 3:
                # 1 previous + 18 Claude + 13 Codex + 4 Gemini + 2 Hermes + 3 Ollama.
                assert (rate, totals) == (246.0, (39,10122,8,68,12)), observations
                db.execute("DELETE FROM threads WHERE id='import'")
                db.execute("UPDATE threads SET tokens_used=0 WHERE id='fork'")
            elif len(observations) == 4:
                assert (rate, totals) == (246.0, (39,112,8,68,12)), observations
                # Only this step needs wall-clock time to expire the ten-second rate window.
                time.sleep(10.1)
            if len(observations) < 5:
                process.stdin.write("\n")
                process.stdin.flush()
        assert process.wait(timeout=5) == 0
        assert len(observations) == 5
        assert observations[-1] == (0.0, (39,112,8,68,12)), observations
    print("Five sources: idle baseline, one-token rate, complete/duplicate rows, fork and WAL deltas, reset, idle decay passed.")
    hermes.close()
    ollama.close()
    db.close()
    env["CODEX_HOME"] = str(home / "older-codex")
    old = Path(env["CODEX_HOME"]) / "sessions/2026/01/01/rollout-legacy.jsonl"
    record(old, {"type":"event_msg", "payload":{"type":"token_count","info":{
        "total_token_usage":{"total_tokens":300}}}})
    result = subprocess.check_output([sys.argv[1], "-m", "aitoken"], env=env, text=True)
    assert "Codex=300 " in result and "Rate: 0.0 tokens/min" in result


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="xrg-ai-usage-") as directory:
        run(Path(directory))
