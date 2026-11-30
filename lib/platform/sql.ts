/**
 * Compiles a `QueryAst` (lib/platform/query.ts) into parameterised SQL and runs
 * it on a connection that is already running as the right database role.
 *
 * Safety rules:
 *  - Every table, column, function and argument name is checked against the
 *    live catalog of the `public` schema before it reaches SQL, then quoted.
 *  - Every value is a bound parameter. Nothing from the AST is concatenated.
 *  - UPDATE and DELETE require at least one filter.
 *  - Reads are capped at 1,000 rows, like Supabase's default.
 * What a role may actually read or write is decided by Postgres: grants and
 * Row Level Security, exactly as before.
 */

import type { Queryable } from "./db.ts";
import type { Filter, PlatformError, QueryAst, QueryResult, RpcAst, TableAst } from "./query.ts";

const MAX_ROWS = 1000;
const IDENT = /^[a-z_][a-z0-9_]{0,62}$/;

interface Relation {
  name: string;
  columns: Map<string, string>; // column -> data type (format_type)
  primaryKey: string[];
  foreignKeys: { column: string; refTable: string; refColumn: string }[];
}

interface FunctionInfo {
  name: string;
  args: { name: string; type: string }[];
  returnsSet: boolean;
  returnKind: "composite" | "scalar" | "void";
}

interface Catalog {
  relations: Map<string, Relation>;
  functions: Map<string, FunctionInfo>;
  loadedAt: number;
}

let catalog: Catalog | null = null;
const CATALOG_TTL_MS = 60_000;

class QueryError extends Error {
  code: string;
  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

async function loadCatalog(client: Queryable): Promise<Catalog> {
  if (catalog && Date.now() - catalog.loadedAt < CATALOG_TTL_MS) return catalog;

  const relations = new Map<string, Relation>();
  const cols = await client.query(
    `SELECT c.relname AS rel, a.attname AS col, format_type(a.atttypid, a.atttypmod) AS type
       FROM pg_catalog.pg_class c
       JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'v', 'm', 'p')`,
  );
  for (const row of cols.rows as { rel: string; col: string; type: string }[]) {
    let rel = relations.get(row.rel);
    if (!rel) {
      rel = { name: row.rel, columns: new Map(), primaryKey: [], foreignKeys: [] };
      relations.set(row.rel, rel);
    }
    rel.columns.set(row.col, row.type);
  }

  const keys = await client.query(
    `SELECT con.contype, c.relname AS rel, a.attname AS col, rc.relname AS ref_rel, ra.attname AS ref_col
       FROM pg_catalog.pg_constraint con
       JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
       JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = con.conkey[1]
       LEFT JOIN pg_catalog.pg_class rc ON rc.oid = con.confrelid
       LEFT JOIN pg_catalog.pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = con.confkey[1]
      WHERE con.connamespace = 'public'::regnamespace AND con.contype IN ('p', 'f')
        AND array_length(con.conkey, 1) = 1`,
  );
  for (const row of keys.rows as { contype: string; rel: string; col: string; ref_rel: string | null; ref_col: string | null }[]) {
    const rel = relations.get(row.rel);
    if (!rel) continue;
    if (row.contype === "p") rel.primaryKey = [row.col];
    else if (row.ref_rel && row.ref_col) rel.foreignKeys.push({ column: row.col, refTable: row.ref_rel, refColumn: row.ref_col });
  }

  const functions = new Map<string, FunctionInfo>();
  const fns = await client.query(
    `SELECT p.proname AS name, p.proretset AS returns_set,
            t.typtype AS ret_typtype, t.typname AS ret_typname,
            coalesce(p.proargnames, '{}') AS arg_names,
            coalesce(p.proargmodes::text[], '{}') AS arg_modes,
            array(SELECT format_type(x, NULL) FROM unnest(coalesce(p.proallargtypes, p.proargtypes::oid[])) AS x) AS arg_types
       FROM pg_catalog.pg_proc p
       JOIN pg_catalog.pg_type t ON t.oid = p.prorettype
      WHERE p.pronamespace = 'public'::regnamespace AND p.prokind = 'f'`,
  );
  for (const row of fns.rows as {
    name: string; returns_set: boolean; ret_typtype: string; ret_typname: string;
    arg_names: string[]; arg_modes: string[]; arg_types: string[];
  }[]) {
    const args: { name: string; type: string }[] = [];
    row.arg_types.forEach((type, index) => {
      const mode = row.arg_modes[index] ?? "i";
      if (mode === "i" || mode === "b" || mode === "v") args.push({ name: row.arg_names[index] ?? "", type });
    });
    const returnKind: FunctionInfo["returnKind"] =
      row.ret_typname === "void" ? "void"
        : row.ret_typtype === "c" || row.ret_typname === "record" ? "composite"
          : "scalar";
    // Overloads: keep the first; the app does not overload public functions.
    if (!functions.has(row.name)) functions.set(row.name, { name: row.name, args, returnsSet: row.returns_set, returnKind });
  }

  catalog = { relations, functions, loadedAt: Date.now() };
  return catalog;
}

/** Test hook: forget the cached catalog (after migrations in tests). */
export function resetCatalogCache(): void {
  catalog = null;
}

function q(ident: string): string {
  if (!IDENT.test(ident)) throw new QueryError("42602", `Invalid identifier: ${ident}`);
  return `"${ident}"`;
}

// Credential tables are never reachable through the query builder, whatever
// the grants say (defence in depth on top of 0014's REVOKEs).
const BLOCKED_RELATIONS = /^auth_/;

function relationOf(cat: Catalog, table: string): Relation {
  const rel = IDENT.test(table) && !BLOCKED_RELATIONS.test(table) ? cat.relations.get(table) : undefined;
  if (!rel) throw new QueryError("42P01", `relation "${table}" does not exist`);
  return rel;
}

function columnOf(rel: Relation, col: string): string {
  if (!IDENT.test(col) || !rel.columns.has(col)) {
    throw new QueryError("42703", `column ${rel.name}.${col} does not exist`);
  }
  return q(col);
}

function isJsonType(type: string | undefined): boolean {
  return type === "jsonb" || type === "json";
}

class Params {
  values: unknown[] = [];
  add(value: unknown, type?: string): string {
    if (isJsonType(type)) {
      this.values.push(value === null || value === undefined ? null : JSON.stringify(value));
      return `$${this.values.length}::${type}`;
    }
    this.values.push(value);
    return `$${this.values.length}`;
  }
}

/** Splits "a, b, rel(c, d)" at top-level commas. */
function splitTopLevel(list: string): string[] {
  const parts: string[] = [];
  let depth = 0;
  let current = "";
  for (const ch of list) {
    if (ch === "(") depth++;
    if (ch === ")") depth--;
    if (ch === "," && depth === 0) {
      parts.push(current.trim());
      current = "";
    } else {
      current += ch;
    }
  }
  if (current.trim()) parts.push(current.trim());
  return parts;
}

function compileColumns(cat: Catalog, rel: Relation, list: string | null, alias: string): string {
  const spec = (list ?? "*").trim() || "*";
  const items = splitTopLevel(spec);
  const out: string[] = [];
  for (const item of items) {
    if (item === "*") {
      out.push(`${alias}.*`);
      continue;
    }
    const embed = /^([a-z_][a-z0-9_]*)\s*\(([\s\S]*)\)$/.exec(item);
    if (embed) {
      const [, relName, inner] = embed;
      const target = relationOf(cat, relName);
      const fk = rel.foreignKeys.find((k) => k.refTable === target.name);
      if (!fk) throw new QueryError("PGRST200", `No relationship from ${rel.name} to ${target.name}`);
      const innerCols = splitTopLevel(inner).map((c) => c.trim());
      const pairs = innerCols.map((c) => `'${c}', r.${columnOf(target, c)}`);
      if (innerCols.some((c) => !IDENT.test(c))) throw new QueryError("42602", "Invalid embedded column list");
      out.push(
        `(SELECT json_build_object(${pairs.join(", ")}) FROM public.${q(target.name)} r ` +
          `WHERE r.${columnOf(target, fk.refColumn)} = ${alias}.${columnOf(rel, fk.column)}) AS ${q(target.name)}`,
      );
      continue;
    }
    out.push(`${alias}.${columnOf(rel, item)}`);
  }
  return out.join(", ");
}

function compileFilter(rel: Relation, filter: Filter, params: Params, alias: string): string {
  const col = `${alias}.${columnOf(rel, filter.col)}`;
  const type = rel.columns.get(filter.col);
  switch (filter.op) {
    case "eq": return `${col} = ${params.add(filter.value, isJsonType(type) ? type : undefined)}`;
    case "neq": return `${col} <> ${params.add(filter.value)}`;
    case "gt": return `${col} > ${params.add(filter.value)}`;
    case "gte": return `${col} >= ${params.add(filter.value)}`;
    case "lt": return `${col} < ${params.add(filter.value)}`;
    case "lte": return `${col} <= ${params.add(filter.value)}`;
    case "like": return `${col} LIKE ${params.add(filter.value)}`;
    case "ilike": return `${col} ILIKE ${params.add(filter.value)}`;
    case "is":
      if (filter.value === null) return `${col} IS NULL`;
      if (filter.value === true) return `${col} IS TRUE`;
      if (filter.value === false) return `${col} IS FALSE`;
      throw new QueryError("22023", "is() accepts null, true or false");
    case "in": {
      if (!Array.isArray(filter.value)) throw new QueryError("22023", "in() needs an array");
      if (filter.value.length === 0) return "false";
      return `${col} = ANY(${params.add(filter.value)})`;
    }
    default:
      throw new QueryError("22023", `Unsupported filter ${String((filter as Filter).op)}`);
  }
}

function compileWhere(rel: Relation, ast: TableAst, params: Params, alias: string): string {
  const clauses = ast.filters.map((f) => compileFilter(rel, f, params, alias));
  for (const group of ast.or) {
    if (group.length) clauses.push(`(${group.map((f) => compileFilter(rel, f, params, alias)).join(" OR ")})`);
  }
  return clauses.length ? ` WHERE ${clauses.join(" AND ")}` : "";
}

function normaliseRows(values: TableAst["values"]): Record<string, unknown>[] {
  if (!values) return [];
  return Array.isArray(values) ? values : [values];
}

function compileTable(cat: Catalog, ast: TableAst): { text: string; values: unknown[] } {
  const rel = relationOf(cat, ast.table);
  const params = new Params();
  const table = `public.${q(rel.name)}`;
  const returning = ast.returning !== null ? ` RETURNING ${compileColumns(cat, rel, ast.returning, table)}` : "";

  if (ast.action === "select") {
    let text = `SELECT ${compileColumns(cat, rel, ast.columns, "t")} FROM ${table} t${compileWhere(rel, ast, params, "t")}`;
    if (ast.order.length) {
      text += ` ORDER BY ${ast.order
        .map((o) => `t.${columnOf(rel, o.col)} ${o.ascending ? "ASC" : "DESC"}${o.nullsFirst === undefined ? "" : o.nullsFirst ? " NULLS FIRST" : " NULLS LAST"}`)
        .join(", ")}`;
    }
    const limit = Math.min(Math.max(Math.trunc(ast.limit ?? MAX_ROWS), 0), MAX_ROWS);
    text += ` LIMIT ${limit}`;
    if (ast.offset) text += ` OFFSET ${Math.max(Math.trunc(ast.offset), 0)}`;
    return { text, values: params.values };
  }

  if (ast.action === "insert" || ast.action === "upsert") {
    const rows = normaliseRows(ast.values);
    if (!rows.length) throw new QueryError("22023", "Nothing to insert");
    const columns = [...new Set(rows.flatMap((r) => Object.keys(r)))];
    columns.forEach((c) => columnOf(rel, c));
    const tuples = rows.map(
      (row) => `(${columns.map((c) => (c in row ? params.add(row[c], rel.columns.get(c)) : "DEFAULT")).join(", ")})`,
    );
    let text = `INSERT INTO ${table} (${columns.map(q).join(", ")}) VALUES ${tuples.join(", ")}`;
    if (ast.action === "upsert") {
      const conflict = (ast.onConflict ? ast.onConflict.split(",").map((c) => c.trim()) : rel.primaryKey);
      if (!conflict.length) throw new QueryError("42P10", `No conflict target for ${rel.name}`);
      conflict.forEach((c) => columnOf(rel, c));
      const updates = columns.filter((c) => !conflict.includes(c));
      text += ` ON CONFLICT (${conflict.map(q).join(", ")}) `;
      text += ast.ignoreDuplicates || !updates.length
        ? "DO NOTHING"
        : `DO UPDATE SET ${updates.map((c) => `${q(c)} = EXCLUDED.${q(c)}`).join(", ")}`;
    }
    return { text: text + returning, values: params.values };
  }

  if (ast.action === "update") {
    const row = normaliseRows(ast.values)[0];
    if (!row || Array.isArray(ast.values)) throw new QueryError("22023", "update() takes one object");
    const sets = Object.keys(row).map((c) => `${columnOf(rel, c)} = ${params.add(row[c], rel.columns.get(c))}`);
    if (!sets.length) throw new QueryError("22023", "Nothing to update");
    const where = compileWhere(rel, ast, params, table);
    if (!where) throw new QueryError("21000", "UPDATE requires a filter");
    return { text: `UPDATE ${table} SET ${sets.join(", ")}${where}${returning}`, values: params.values };
  }

  // delete
  const where = compileWhere(rel, ast, params, table);
  if (!where) throw new QueryError("21000", "DELETE requires a filter");
  return { text: `DELETE FROM ${table}${where}${returning}`, values: params.values };
}

function compileRpc(cat: Catalog, ast: RpcAst): { text: string; values: unknown[]; fn: FunctionInfo } {
  const fn = IDENT.test(ast.fn) ? cat.functions.get(ast.fn) : undefined;
  if (!fn) throw new QueryError("42883", `function public.${ast.fn} does not exist`);
  const params = new Params();
  const named: string[] = [];
  for (const [key, value] of Object.entries(ast.args ?? {})) {
    if (value === undefined) continue;
    const arg = fn.args.find((a) => a.name === key);
    if (!arg) throw new QueryError("42883", `function public.${fn.name} has no argument ${key}`);
    const placeholder = params.add(value, isJsonType(arg.type) ? arg.type : undefined);
    named.push(`${q(key)} => ${isJsonType(arg.type) ? placeholder : `${placeholder}::${arg.type}`}`);
  }
  const call = `public.${q(fn.name)}(${named.join(", ")})`;
  const text = fn.returnKind === "scalar" || fn.returnKind === "void" ? `SELECT ${call} AS value` : `SELECT * FROM ${call}`;
  return { text, values: params.values, fn };
}

function applySingle<T>(rows: T[], mode: "one" | "maybe" | null): QueryResult {
  if (mode === null) return { data: rows, error: null };
  if (rows.length === 1) return { data: rows[0], error: null };
  if (rows.length === 0 && mode === "maybe") return { data: null, error: null };
  return {
    data: null,
    error: {
      code: "PGRST116",
      message: "JSON object requested, multiple (or no) rows returned",
      details: `The result contains ${rows.length} rows`,
    },
  };
}

export function toPlatformError(error: unknown): PlatformError {
  if (error instanceof QueryError) return { code: error.code, message: error.message };
  const e = error as { code?: string; message?: string; detail?: string; hint?: string };
  return {
    code: typeof e?.code === "string" ? e.code : "internal_error",
    message: typeof e?.message === "string" ? e.message : "Database error",
    details: e?.detail ?? null,
    hint: e?.hint ?? null,
  };
}

/** Executes the AST on `client` (which already runs as the right role). */
export async function executeAst(client: Queryable, ast: QueryAst): Promise<QueryResult> {
  try {
    const cat = await loadCatalog(client);
    if (ast.kind === "rpc") {
      const { text, values, fn } = compileRpc(cat, ast);
      const result = await client.query(text, values);
      const rows = result.rows as Record<string, unknown>[];
      if (fn.returnKind === "void") return { data: null, error: null };
      if (fn.returnKind === "scalar") {
        const scalars = rows.map((r) => r.value);
        return fn.returnsSet ? applySingle(scalars, ast.single) : { data: scalars[0] ?? null, error: null };
      }
      if (fn.returnsSet) return applySingle(rows, ast.single);
      // A composite non-set function returns one row; all-null means "no row".
      const row = rows[0] ?? null;
      const empty = row && Object.values(row).every((v) => v === null);
      return applySingle(row && !empty ? [row] : [], ast.single ?? "maybe");
    }

    if (ast.kind !== "table") throw new QueryError("22023", "Unknown query kind");
    const { text, values } = compileTable(cat, ast);
    const result = await client.query(text, values);
    if (ast.action !== "select" && ast.returning === null) return { data: null, error: null };
    return applySingle(result.rows, ast.single);
  } catch (error) {
    return { data: null, error: toPlatformError(error) };
  }
}
