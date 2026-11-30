#!/usr/bin/env node
/**
 * Applies the database schema to Neon before `next build`.
 *
 *   1. database/00_platform.sql   every run (idempotent platform layer)
 *   2. database/baseline/*.sql    once (the original StreamLounge schema)
 *   3. database/migrations/*.sql  once each, in filename order
 *
 * Applied files are recorded in platform.schema_migrations with a checksum. A
 * file that was applied and later EDITED fails the build instead of being
 * silently skipped or re-run. Each file runs in its own transaction; a
 * Postgres advisory lock stops two concurrent builds from migrating at once.
 *
 * Uses DATABASE_URL_UNPOOLED (direct connection, needed for DDL and session
 * locks), falling back to DATABASE_URL. With neither set (local builds without
 * a database) it skips and lets the build continue.
 *
 * Note: preview and production builds share one Neon database. Migrations must
 * stay additive and idempotent, which every file here is.
 */
import { createHash } from "node:crypto";
import { readdir, readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { Pool } from "@neondatabase/serverless";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const connectionString = process.env.DATABASE_URL_UNPOOLED?.trim() || process.env.DATABASE_URL?.trim();

if (!connectionString) {
  console.log("[migrate] No DATABASE_URL set — skipping database migrations.");
  process.exit(0);
}

const LOCK_KEY = 7_420_011; // arbitrary, stable

async function sqlFiles(dir) {
  const names = (await readdir(path.join(root, dir))).filter((n) => n.endsWith(".sql")).sort();
  return names.map((n) => path.join(dir, n));
}

const pool = new Pool({ connectionString, max: 1 });
const client = await pool.connect();

try {
  await client.query("SELECT pg_advisory_lock($1)", [LOCK_KEY]);

  const platform = await readFile(path.join(root, "database/00_platform.sql"), "utf8");
  await client.query("BEGIN");
  await client.query(platform);
  await client.query(`
    CREATE SCHEMA IF NOT EXISTS platform;
    CREATE TABLE IF NOT EXISTS platform.schema_migrations (
      name        text PRIMARY KEY,
      checksum    text NOT NULL,
      applied_at  timestamptz NOT NULL DEFAULT now()
    );
    REVOKE ALL ON SCHEMA platform FROM PUBLIC;
  `);
  await client.query("COMMIT");
  console.log("[migrate] platform layer ok");

  const { rows } = await client.query("SELECT name, checksum FROM platform.schema_migrations");
  const applied = new Map(rows.map((r) => [r.name, r.checksum]));

  const files = [...(await sqlFiles("database/baseline")), ...(await sqlFiles("database/migrations"))];
  let ran = 0;
  for (const file of files) {
    const sql = await readFile(path.join(root, file), "utf8");
    const checksum = createHash("sha256").update(sql).digest("hex");
    const previous = applied.get(file);
    if (previous) {
      if (previous !== checksum) {
        throw new Error(
          `${file} was already applied but has since been edited. Never edit an applied migration — add a new one.`,
        );
      }
      continue;
    }
    console.log(`[migrate] applying ${file}`);
    await client.query("BEGIN");
    try {
      await client.query(sql);
      await client.query("INSERT INTO platform.schema_migrations (name, checksum) VALUES ($1, $2)", [file, checksum]);
      await client.query("COMMIT");
      ran++;
    } catch (error) {
      await client.query("ROLLBACK").catch(() => {});
      throw new Error(`${file} failed: ${error instanceof Error ? error.message : error}`);
    }
  }
  console.log(ran ? `[migrate] applied ${ran} file(s)` : "[migrate] database is up to date");
} catch (error) {
  console.error("[migrate] FAILED:", error instanceof Error ? error.message : error);
  process.exitCode = 1;
} finally {
  await client.query("SELECT pg_advisory_unlock($1)", [LOCK_KEY]).catch(() => {});
  client.release();
  await pool.end();
}
