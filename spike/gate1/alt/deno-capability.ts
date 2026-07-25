// Can Deno do what the harness needs: UDS listener + SQLite + permission model?
const results: string[] = [];
try {
  const { DatabaseSync } = await import("node:sqlite");
  const db = new DatabaseSync(":memory:");
  db.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)");
  db.prepare("INSERT INTO kv VALUES (?, ?)").run("a", "b");
  const row = db.prepare("SELECT v FROM kv WHERE k = ?").get("a") as { v: string };
  results.push(`sqlite: ok (${row.v})`);
} catch (e) { results.push(`sqlite: FAILED ${e}`); }

try {
  const listener = Deno.listen({ transport: "unix", path: "/tmp/deno-cap.sock" });
  results.push("uds listen: ok");
  listener.close();
  try { Deno.removeSync("/tmp/deno-cap.sock"); } catch { /* already gone */ }
} catch (e) { results.push(`uds listen: FAILED ${e}`); }

try {
  Deno.readTextFileSync("/etc/hosts");
  results.push("read /etc/hosts: ALLOWED");
} catch (e) { results.push(`read /etc/hosts: DENIED (${(e as Error).name})`); }

console.log(results.join("\n"));
