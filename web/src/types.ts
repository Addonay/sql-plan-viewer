export type DatabaseName = 'northwind' | 'hospital';

export type Cell = number | string | null;

export interface PlanNode {
  op: string;
  /** 'hash' | 'nested' | 'index' for joins, 'equality' | 'range' for index scans. */
  method?: string;
  table?: string;
  detail: string;
  filter: string;
  estRows: number;
  estSelf: number;
  estCost: number;
  disabled: boolean;
  ran: boolean;
  actualRows: number;
  actualWork: number;
  actualTotal: number;
  loops: number;
  children: PlanNode[];
}

export interface Settings {
  join_reorder: boolean;
  enable_hashjoin: boolean;
  enable_nestloop: boolean;
  enable_indexscan: boolean;
  extended_stats: boolean;
}

export interface SearchEntry {
  tables: string[];
  estRows: number;
  estCost: number;
  op: string;
}

export interface SelectResult {
  kind: 'select';
  executed: boolean;
  columns: string[];
  rows: Cell[][];
  rowCount: number;
  truncated: boolean;
  stopped: boolean;
  workBudget: number;
  totalWork: number;
  estCost: number;
  strategy: string;
  plansConsidered: number;
  settings: Settings;
  tables: { alias: string; table: string; rows: number; analyzed: boolean }[];
  search: SearchEntry[];
  plan: PlanNode;
}

export interface OkResult {
  kind: 'ok';
  message: string;
}

export interface ErrorResult {
  kind: 'error';
  errorKind: string;
  message: string;
}

export type StatementResult = SelectResult | OkResult | ErrorResult;

export interface ColumnInfo {
  name: string;
  type: string;
  ndv?: number;
  nullFrac?: number;
  min?: number | null;
  max?: number | null;
  histogram?: number[];
  mcv?: { value: Cell; freq: number }[];
}

export interface TableInfo {
  name: string;
  rows: number;
  analyzed: boolean;
  /** Row count when ANALYZE last ran; differs from rows when statistics are stale. */
  statsRows: number;
  indexes: { name: string; column: string }[];
  columns: ColumnInfo[];
  dependencies: { from: string; to: string; degree: number }[];
}

export interface CatalogInfo {
  settings: Settings;
  tables: TableInfo[];
}
