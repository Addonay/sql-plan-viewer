// Thin wrapper around the Zig engine compiled to WebAssembly.

import type { CatalogInfo, StatementResult } from './types';

interface Exports {
  memory: WebAssembly.Memory;
  sqlpv_alloc(len: number): number;
  sqlpv_free(ptr: number, len: number): void;
  sqlpv_exec(ptr: number, len: number): void;
  sqlpv_catalog(): void;
  sqlpv_load_sample(): void;
  sqlpv_reset(): void;
  sqlpv_result_ptr(): number;
  sqlpv_result_len(): number;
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
    const { memory, sqlpv_result_ptr, sqlpv_result_len } = this.x;
    return decoder.decode(new Uint8Array(memory.buffer, sqlpv_result_ptr(), sqlpv_result_len()));
  }

  /** Runs a script; returns one result per statement (stopping at the first error). */
  exec(sql: string): { results: StatementResult[]; ms: number } {
    const bytes = encoder.encode(sql);
    const ptr = this.x.sqlpv_alloc(Math.max(1, bytes.length));
    new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
    const t0 = performance.now();
    this.x.sqlpv_exec(ptr, bytes.length);
    const ms = performance.now() - t0;
    this.x.sqlpv_free(ptr, Math.max(1, bytes.length));
    return { results: JSON.parse(this.result()).results, ms };
  }

  loadSample(): CatalogInfo {
    this.x.sqlpv_load_sample();
    return JSON.parse(this.result());
  }

  catalog(): CatalogInfo {
    this.x.sqlpv_catalog();
    return JSON.parse(this.result());
  }
}
