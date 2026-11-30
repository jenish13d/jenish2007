#!/usr/bin/env node
/**
 * Loads StreamLounge's built-in soundboard presets during the build.
 *
 * For each entry in database/presets/sounds.json:
 *   1. if storage.objects has no soundboard-audio/presets/<file> row, upload
 *      the file to the private Blob store and record it;
 *   2. if there is no preset row (creator_id IS NULL) for that path, add one.
 *
 * Safe to run on every build: existing files and rows are left alone, so a
 * preset an admin renamed or disabled keeps its changes. Skips quietly when
 * the database or Blob token is not configured (local builds). A failure here
 * is logged but never fails the build — presets are content, not code.
 */
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { Pool } from "@neondatabase/serverless";
import { put } from "@vercel/blob";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const connectionString = process.env.DATABASE_URL_UNPOOLED?.trim() || process.env.DATABASE_URL?.trim();
const token = process.env.BLOB_READ_WRITE_TOKEN?.trim();

const BUCKET = "soundboard-audio";
const SORT_BASE = 1000; // presets sort after anything a creator orders by hand

if (!connectionString || !token) {
  console.log("[presets] database or Blob token not set — skipping preset sounds.");
  process.exit(0);
}

const pool = new Pool({ connectionString, max: 1 });

try {
  const catalog = JSON.parse(await readFile(path.join(root, "database/presets/sounds.json"), "utf8"));
  let uploaded = 0;
  let added = 0;

  for (const [index, entry] of catalog.entries()) {
    const objectName = `presets/${entry.file}`;

    const existing = await pool.query(
      "SELECT 1 FROM storage.objects WHERE bucket_id = $1 AND name = $2",
      [BUCKET, objectName],
    );
    if (existing.rowCount === 0) {
      const bytes = await readFile(path.join(root, "database/presets/sounds", entry.file));
      await put(`${BUCKET}/${objectName}`, bytes, {
        access: "private",
        contentType: "audio/mpeg",
        addRandomSuffix: false,
        allowOverwrite: true,
        token,
      });
      await pool.query(
        `INSERT INTO storage.objects (bucket_id, name, owner, size, content_type)
         VALUES ($1, $2, NULL, $3, 'audio/mpeg')
         ON CONFLICT (bucket_id, name) DO NOTHING`,
        [BUCKET, objectName, bytes.length],
      );
      uploaded++;
    }

    const inserted = await pool.query(
      `INSERT INTO public.soundboard_sounds (creator_id, name, description, storage_path, category, enabled, sort_order)
       SELECT NULL, $1, $2, $3, 'meme', true, $4
        WHERE NOT EXISTS (
          SELECT 1 FROM public.soundboard_sounds WHERE creator_id IS NULL AND storage_path = $3
        )`,
      [entry.name, entry.description ?? null, objectName, SORT_BASE + index],
    );
    added += inserted.rowCount ?? 0;
  }

  console.log(
    uploaded || added
      ? `[presets] uploaded ${uploaded} file(s), added ${added} preset(s)`
      : `[presets] ${catalog.length} preset sounds already in place`,
  );
} catch (error) {
  console.error("[presets] could not load preset sounds:", error instanceof Error ? error.message : error);
} finally {
  await pool.end();
}
