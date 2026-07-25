// Gate 1 runtime packaging spike — THROWAWAY.
//
// This is not the production harness. It exists only to answer the go/no-go
// questions in local/research/reviewed-implementation-plan.md: can a compiled
// runtime be embedded, signed, and launched inside the app bundle without
// leaving an arbitrary code-execution escape, and are SQLite and crash/restart
// behaviour reliable across both architectures.
//
// Protocol here is newline-delimited JSON for brevity. Protocol v1 (Milestone 4)
// requires bounded length-prefixed framing and is deliberately out of scope.

import { Database } from "bun:sqlite";
import { unlinkSync } from "node:fs";

const socketPath = process.env.SPIKE_SOCKET;
const databasePath = process.env.SPIKE_DB ?? ":memory:";

if (!socketPath) {
  console.error("SPIKE_SOCKET is required");
  process.exit(2);
}

// The socket must not survive a previous unclean exit.
try {
  unlinkSync(socketPath);
} catch {
  // Nothing to remove.
}

const database = new Database(databasePath, { create: true });

/** Minimal forward-only migration ladder, to prove migration works at all. */
function migrate(db: Database): number {
  db.run("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)");
  const row = db.query("SELECT version FROM schema_version LIMIT 1").get() as
    | { version: number }
    | null;

  let version = row?.version ?? 0;
  if (version === 0) {
    db.run("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)");
    db.run("DELETE FROM schema_version");
    db.run("INSERT INTO schema_version (version) VALUES (1)");
    version = 1;
  }
  if (version === 1) {
    db.run("ALTER TABLE kv ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0");
    db.run("UPDATE schema_version SET version = 2");
    version = 2;
  }
  return version;
}

const schemaVersion = migrate(database);

/**
 * Reports what ambient configuration the process can actually observe.
 * The escape probes read this to distinguish "we passed the flag" from
 * "the flag had the effect we assumed".
 */
function environmentReport() {
  return {
    pid: process.pid,
    execPath: process.execPath,
    argv: process.argv,
    cwd: process.cwd(),
    // If dotenv autoload is genuinely disabled, a .env beside the binary must
    // not appear here.
    sawDotenvMarker: process.env.SPIKE_DOTENV_MARKER ?? null,
    sawBunOptions: process.env.BUN_OPTIONS ?? null,
    sawBunBeBun: process.env.BUN_BE_BUN ?? null,
    // Present only if bunfig.toml was autoloaded into the runtime config.
    bunConfigVisible: typeof Bun.env.BUN_CONFIG_REGISTRY === "string",
  };
}

function handle(message: Record<string, unknown>): Record<string, unknown> {
  switch (message.op) {
    case "health":
      return { ok: true, pid: process.pid, bun: Bun.version, schemaVersion };

    case "echo":
      return { ok: true, payload: message.payload ?? null };

    case "db.put": {
      const key = String(message.key ?? "");
      const value = String(message.value ?? "");
      database.run(
        "INSERT INTO kv (key, value, updated_at) VALUES (?, ?, ?) " +
          "ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
        [key, value, Date.now()],
      );
      return { ok: true };
    }

    case "db.get": {
      const key = String(message.key ?? "");
      const row = database.query("SELECT value FROM kv WHERE key = ?").get(key) as
        | { value: string }
        | null;
      return { ok: true, value: row?.value ?? null };
    }

    case "env":
      return { ok: true, env: environmentReport() };

    case "crash":
      // Hard, immediate death so the parent observes an abnormal exit rather
      // than a graceful shutdown.
      process.kill(process.pid, "SIGKILL");
      return { ok: false };

    default:
      return { ok: false, error: `unknown op: ${String(message.op)}` };
  }
}

Bun.listen<{ buffer: string }>({
  unix: socketPath,
  socket: {
    open(socket) {
      socket.data = { buffer: "" };
    },
    data(socket, chunk) {
      socket.data.buffer += chunk.toString();

      let newlineIndex: number;
      while ((newlineIndex = socket.data.buffer.indexOf("\n")) !== -1) {
        const line = socket.data.buffer.slice(0, newlineIndex);
        socket.data.buffer = socket.data.buffer.slice(newlineIndex + 1);
        if (line.trim() === "") continue;

        let response: Record<string, unknown>;
        try {
          response = handle(JSON.parse(line));
        } catch (error) {
          response = { ok: false, error: String(error) };
        }
        socket.write(JSON.stringify(response) + "\n");
      }
    },
  },
});

console.log(`spike-sidecar listening pid=${process.pid} schema=${schemaVersion}`);
