/**
 * Query builder with the same chaining API the app already used
 * (`from(t).select(...).eq(...).maybeSingle()`, `rpc(fn, args)`).
 *
 * It never builds SQL. It records a small, declarative description of the
 * query (a `QueryAst`) and hands it to an executor:
 *   - on the server, `lib/platform/sql.ts` compiles it to parameterised SQL and
 *     runs it as the requesting user's database role (RLS applies);
 *   - in the browser, it is POSTed to `/api/db`, which does the same after
 *     resolving the session from the cookie.
 * The server validates every identifier against the live catalog, so a
 * tampered AST can name nothing that does not exist, and values are always
 * bound parameters.
 */

export type FilterOp = "eq" | "neq" | "gt" | "gte" | "lt" | "lte" | "like" | "ilike" | "is" | "in";
export type Scalar = string | number | boolean | null;

export interface Filter {
  col: string;
  op: FilterOp;
  value: Scalar | Scalar[];
}

export interface OrderBy {
  col: string;
  ascending: boolean;
  nullsFirst?: boolean;
}

export type SingleMode = "one" | "maybe" | null;

export interface TableAst {
  kind: "table";
  table: string;
  action: "select" | "insert" | "update" | "upsert" | "delete";
  columns: string | null;
  values?: Record<string, unknown> | Record<string, unknown>[];
  onConflict?: string;
  ignoreDuplicates?: boolean;
  filters: Filter[];
  or: Filter[][];
  order: OrderBy[];
  limit?: number;
  offset?: number;
  returning: string | null;
  single: SingleMode;
}

export interface RpcAst {
  kind: "rpc";
  fn: string;
  args: Record<string, unknown>;
  single: SingleMode;
}

export type QueryAst = TableAst | RpcAst;

export interface PlatformError {
  message: string;
  code: string;
  details?: string | null;
  hint?: string | null;
}

// Callers were written against an untyped client; rows stay loosely typed.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type Row = any;

export interface QueryResult<T = Row> {
  data: T | null;
  error: PlatformError | null;
}

export type Executor = (ast: QueryAst) => Promise<QueryResult>;

const OR_OPS = new Set<FilterOp>(["eq", "neq", "gt", "gte", "lt", "lte", "like", "ilike", "is"]);

function parseOrValue(op: FilterOp, raw: string): Scalar {
  if (op === "is") {
    if (raw === "null") return null;
    if (raw === "true") return true;
    if (raw === "false") return false;
    throw new Error(`Unsupported .or() is-value: ${raw}`);
  }
  return raw;
}

/** Parses PostgREST-style `a.eq.1,b.is.null` (no nesting, no quoted commas). */
export function parseOrExpression(expression: string): Filter[] {
  return expression.split(",").map((part) => {
    const first = part.indexOf(".");
    const second = part.indexOf(".", first + 1);
    if (first < 1 || second < 0) throw new Error(`Unsupported .or() term: ${part}`);
    const col = part.slice(0, first).trim();
    const op = part.slice(first + 1, second).trim() as FilterOp;
    if (!OR_OPS.has(op)) throw new Error(`Unsupported .or() operator: ${op}`);
    return { col, op, value: parseOrValue(op, part.slice(second + 1).trim()) };
  });
}

class Thenable<T> implements PromiseLike<QueryResult<T>> {
  protected executor: Executor;
  protected ast: QueryAst;

  constructor(executor: Executor, ast: QueryAst) {
    this.executor = executor;
    this.ast = ast;
  }

  then<R1 = QueryResult<T>, R2 = never>(
    onfulfilled?: ((value: QueryResult<T>) => R1 | PromiseLike<R1>) | null,
    onrejected?: ((reason: unknown) => R2 | PromiseLike<R2>) | null,
  ): PromiseLike<R1 | R2> {
    return this.run().then(onfulfilled, onrejected);
  }

  private async run(): Promise<QueryResult<T>> {
    try {
      return (await this.executor(this.ast)) as QueryResult<T>;
    } catch (error) {
      return {
        data: null,
        error: { code: "client_error", message: error instanceof Error ? error.message : String(error) },
      };
    }
  }
}

export class FilterBuilder<T = Row[]> extends Thenable<T> {
  private get t(): TableAst {
    return this.ast as TableAst;
  }

  private add(col: string, op: FilterOp, value: Scalar | Scalar[]): this {
    this.t.filters.push({ col, op, value });
    return this;
  }

  eq(col: string, value: Scalar) { return this.add(col, "eq", value); }
  neq(col: string, value: Scalar) { return this.add(col, "neq", value); }
  gt(col: string, value: Scalar) { return this.add(col, "gt", value); }
  gte(col: string, value: Scalar) { return this.add(col, "gte", value); }
  lt(col: string, value: Scalar) { return this.add(col, "lt", value); }
  lte(col: string, value: Scalar) { return this.add(col, "lte", value); }
  like(col: string, pattern: string) { return this.add(col, "like", pattern); }
  ilike(col: string, pattern: string) { return this.add(col, "ilike", pattern); }
  is(col: string, value: null | boolean) { return this.add(col, "is", value); }
  in(col: string, values: Scalar[]) { return this.add(col, "in", values); }

  or(expression: string): this {
    this.t.or.push(parseOrExpression(expression));
    return this;
  }

  order(col: string, options: { ascending?: boolean; nullsFirst?: boolean } = {}): this {
    this.t.order.push({ col, ascending: options.ascending ?? true, nullsFirst: options.nullsFirst });
    return this;
  }

  limit(count: number): this {
    this.t.limit = count;
    return this;
  }

  range(from: number, to: number): this {
    this.t.offset = from;
    this.t.limit = to - from + 1;
    return this;
  }

  /** After insert/update/upsert/delete: return the affected rows. */
  select(columns = "*"): this {
    if (this.t.action === "select") this.t.columns = columns;
    else this.t.returning = columns;
    return this;
  }

  single<R = Row>(): Thenable<R> {
    this.t.single = "one";
    return this as unknown as Thenable<R>;
  }

  maybeSingle<R = Row>(): Thenable<R> {
    this.t.single = "maybe";
    return this as unknown as Thenable<R>;
  }
}

export class TableQuery {
  private executor: Executor;
  private table: string;

  constructor(executor: Executor, table: string) {
    this.executor = executor;
    this.table = table;
  }

  private build(action: TableAst["action"], extra: Partial<TableAst> = {}): TableAst {
    return {
      kind: "table",
      table: this.table,
      action,
      columns: null,
      filters: [],
      or: [],
      order: [],
      returning: null,
      single: null,
      ...extra,
    };
  }

  select(columns = "*"): FilterBuilder {
    return new FilterBuilder(this.executor, this.build("select", { columns }));
  }

  insert(values: Record<string, unknown> | Record<string, unknown>[]): FilterBuilder {
    return new FilterBuilder(this.executor, this.build("insert", { values }));
  }

  update(values: Record<string, unknown>): FilterBuilder {
    return new FilterBuilder(this.executor, this.build("update", { values }));
  }

  upsert(
    values: Record<string, unknown> | Record<string, unknown>[],
    options: { onConflict?: string; ignoreDuplicates?: boolean } = {},
  ): FilterBuilder {
    return new FilterBuilder(
      this.executor,
      this.build("upsert", { values, onConflict: options.onConflict, ignoreDuplicates: options.ignoreDuplicates }),
    );
  }

  delete(): FilterBuilder {
    return new FilterBuilder(this.executor, this.build("delete"));
  }
}

export class RpcQuery<T = Row> extends Thenable<T> {
  single<R = Row>(): Thenable<R> {
    (this.ast as RpcAst).single = "one";
    return this as unknown as Thenable<R>;
  }

  maybeSingle<R = Row>(): Thenable<R> {
    (this.ast as RpcAst).single = "maybe";
    return this as unknown as Thenable<R>;
  }
}

export class DataClient {
  protected executor: Executor;

  constructor(executor: Executor) {
    this.executor = executor;
  }

  from(table: string): TableQuery {
    return new TableQuery(this.executor, table);
  }

  rpc<T = Row>(fn: string, args: Record<string, unknown> = {}): RpcQuery<T> {
    return new RpcQuery<T>(this.executor, { kind: "rpc", fn, args, single: null });
  }
}
