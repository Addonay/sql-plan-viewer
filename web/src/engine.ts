// Thin wrapper around the Zig engine compiled to WebAssembly.

import type { CatalogInfo, DatabaseName, StatementResult } from './types';

interface Exports {
  memory: WebAssembly.Memory;
  rowtrace_alloc(len: number): number;
  rowtrace_free(ptr: number, len: number): void;
  rowtrace_exec(ptr: number, len: number): void;
  rowtrace_catalog(): void;
  rowtrace_load_sample(which: number): void;
  rowtrace_reset(): void;
  rowtrace_result_ptr(): number;
  rowtrace_result_len(): number;
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export class Engine {
  private constructor(private x: Exports) {}

  static async load(url: string): Promise<Engine> {
    const res = await fetch(url);
    if (!res.ok) throw new Error(`could not fetch ${url}: ${res.status}`);
    const { instance } = await WebAssembly.instantiate(await res.arrayBuffer(), {});
    return new Engine(instance.exports as unknown as Exports);
  }

  private result(): string {
    const { memory, rowtrace_result_ptr, rowtrace_result_len } = this.x;
    return decoder.decode(new Uint8Array(memory.buffer, rowtrace_result_ptr(), rowtrace_result_len()));
  }

  /** Runs a script; returns one result per statement (stopping at the first error). */
  exec(sql: string): { results: StatementResult[]; ms: number } {
    const bytes = encoder.encode(sql);
    const ptr = this.x.rowtrace_alloc(Math.max(1, bytes.length));
    new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
    const t0 = performance.now();
    this.x.rowtrace_exec(ptr, bytes.length);
    const ms = performance.now() - t0;
    this.x.rowtrace_free(ptr, Math.max(1, bytes.length));
    return { results: JSON.parse(this.result()).results, ms };
  }

  /** Replaces everything with a freshly generated demo database. */
  loadSample(db: DatabaseName): CatalogInfo {
    this.x.rowtrace_load_sample(db === 'hospital' ? 1 : 0);
    return JSON.parse(this.result());
  }

  catalog(): CatalogInfo {
    this.x.rowtrace_catalog();
    return JSON.parse(this.result());
  }
}
