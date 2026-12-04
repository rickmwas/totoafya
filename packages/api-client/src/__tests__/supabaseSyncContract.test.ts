import { describe, it, expect, vi, beforeEach } from 'vitest';
import { SupabaseDataClient } from '../live/SupabaseDataClient';

function createMemoryStorage() {
  const store = new Map<string, string>();
  return {
    getItem: (k: string) => (store.has(k) ? store.get(k)! : null),
    setItem: (k: string, v: string) => {
      store.set(k, v);
    },
    removeItem: (k: string) => {
      store.delete(k);
    },
    clear: () => store.clear(),
  };
}

describe('SupabaseDataClient Offline Sync Contract', () => {
  const OUTBOX_KEY = 'totoafya_live_mutation_outbox';
  let mockRpc: ReturnType<typeof vi.fn>;
  let mockFrom: ReturnType<typeof vi.fn>;
  let client: SupabaseDataClient;

  beforeEach(() => {
    const ls = createMemoryStorage();
    vi.stubGlobal('localStorage', ls);
    vi.stubGlobal('navigator', { onLine: true });
    vi.stubGlobal('WebSocket', class {});

    mockRpc = vi.fn();
    mockFrom = vi.fn(() => {
      throw new Error('Direct REST fallback must never be called during sync()');
    });

    client = new SupabaseDataClient(
      'https://test.supabase.co',
      'test-anon-key'
    );

    (client as any).supabase = {
      rpc: mockRpc,
      from: mockFrom,
      auth: {
        getSession: vi.fn().mockResolvedValue({ data: { session: null } }),
        onAuthStateChange: vi.fn(),
      },
    };
  });

  it('removes applied and skipped items while preserving failed items with original client_mutation_id', async () => {
    const m1 = '11111111-1111-1111-1111-111111111111';
    const m2 = '22222222-2222-2222-2222-222222222222';
    const m3 = '33333333-3333-3333-3333-333333333333';

    localStorage.setItem(
      OUTBOX_KEY,
      JSON.stringify([
        { id: m1, client_mutation_id: m1, table: 'anc_visits', action: 'create', payload: { notes: 'a' }, timestamp: '2026-01-01T00:00:00Z', attempts: 0 },
        { id: m2, client_mutation_id: m2, table: 'anc_visits', action: 'create', payload: { notes: 'b' }, timestamp: '2026-01-01T00:00:01Z', attempts: 0 },
        { id: m3, client_mutation_id: m3, table: 'anc_visits', action: 'create', payload: { notes: 'c' }, timestamp: '2026-01-01T00:00:02Z', attempts: 0 },
      ])
    );

    mockRpc.mockResolvedValueOnce({
      data: {
        success: false,
        processed_count: 1,
        skipped_count: 1,
        error_count: 1,
        results: [
          { client_mutation_id: m1, table: 'anc_visits', status: 'applied' },
          { client_mutation_id: m2, table: 'anc_visits', status: 'skipped' },
          { client_mutation_id: m3, table: 'anc_visits', status: 'error', error: 'Target mother_id is outside caller facility' },
        ],
      },
      error: null,
    });

    const res = await client.sync();

    expect(mockFrom).not.toHaveBeenCalled();
    expect(res.success).toBe(false);
    expect(res.syncedCount).toBe(2);
    expect(res.errors).toHaveLength(1);
    expect(res.errors![0].id).toBe(m3);

    const remaining = JSON.parse(localStorage.getItem(OUTBOX_KEY)!);
    expect(remaining).toHaveLength(1);
    expect(remaining[0].client_mutation_id).toBe(m3);
    expect(remaining[0].attempts).toBe(1);
  });

  it('preserves entire outbox on network timeout and deduplicates via skipped on retry without REST fallback', async () => {
    const m1 = '44444444-4444-4444-4444-444444444444';
    localStorage.setItem(
      OUTBOX_KEY,
      JSON.stringify([
        { id: m1, client_mutation_id: m1, table: 'anc_visits', action: 'create', payload: { notes: 'timeout' }, timestamp: '2026-01-01T00:00:00Z', attempts: 0 },
      ])
    );

    // Server committed, but response lost to network timeout
    mockRpc.mockRejectedValueOnce(new Error('Network request timed out'));
    const first = await client.sync();

    expect(mockFrom).not.toHaveBeenCalled();
    expect(first.success).toBe(false);
    expect(first.syncedCount).toBe(0);
    const afterTimeout = JSON.parse(localStorage.getItem(OUTBOX_KEY)!);
    expect(afterTimeout).toHaveLength(1);
    expect(afterTimeout[0].client_mutation_id).toBe(m1);

    // Retry with same client_mutation_id -> server returns skipped
    mockRpc.mockResolvedValueOnce({
      data: {
        success: true,
        processed_count: 0,
        skipped_count: 1,
        error_count: 0,
        results: [{ client_mutation_id: m1, table: 'anc_visits', status: 'skipped' }],
      },
      error: null,
    });

    const retry = await client.sync();
    expect(mockFrom).not.toHaveBeenCalled();
    expect(retry.success).toBe(true);
    expect(retry.syncedCount).toBe(1);
    expect(JSON.parse(localStorage.getItem(OUTBOX_KEY)!)).toHaveLength(0);
  });
});
