import { describe, it, expect, vi, beforeEach } from 'vitest';
import { SupabaseDataClient } from '../live/SupabaseDataClient';
import { redactPII } from '../../../../supabase/functions/care-coordinator/sniffer';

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

describe('Phase 1 Security Contracts', () => {
  let client: SupabaseDataClient;
  let mockFunctionsInvoke: ReturnType<typeof vi.fn>;
  let mockFrom: ReturnType<typeof vi.fn>;
  let mockSignOut: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    vi.stubGlobal('localStorage', createMemoryStorage());
    vi.stubGlobal('navigator', { onLine: true });
    vi.stubGlobal('WebSocket', class {});

    mockFunctionsInvoke = vi.fn();
    mockFrom = vi.fn();
    mockSignOut = vi.fn().mockResolvedValue({ error: null });

    client = new SupabaseDataClient('https://test.supabase.co', 'test-anon-key');
    (client as any).supabase = {
      functions: { invoke: mockFunctionsInvoke },
      from: mockFrom,
      auth: {
        signOut: mockSignOut,
        getSession: vi.fn().mockResolvedValue({ data: { session: null } }),
        onAuthStateChange: vi.fn(),
      },
    };
    (client as any).payments = new (client.payments.constructor as any)((client as any).supabase);
    (client as any).ai = new (client.ai.constructor as any)((client as any).supabase);
    (client as any).auth = new (client.auth.constructor as any)((client as any).supabase);
  });

  it('PaymentService fails closed without synthetic checkout IDs or fake completed status', async () => {
    mockFunctionsInvoke.mockResolvedValueOnce({ data: null, error: new Error('Function not found') });
    await expect(client.payments.initiateSTKPush('+254712345678', 150, 'monthly')).rejects.toThrow();

    mockFrom.mockReturnValueOnce({
      select: () => ({
        or: () => ({
          maybeSingle: async () => ({ data: null, error: new Error('relation "payments" does not exist') }),
        }),
      }),
    });
    await expect(client.payments.checkPaymentStatus('ws_CO_real_123')).rejects.toThrow();

    mockFrom.mockReturnValueOnce({
      select: () => ({
        eq: () => ({
          maybeSingle: async () => ({ data: null, error: new Error('DB error') }),
        }),
      }),
    });
    const sub = await client.payments.getSubscriptionStatus('mother-1');
    expect(sub.status).toBe('inactive');
  });

  it('AIService preserves emergency response and redflags from clinical-ai', async () => {
    mockFunctionsInvoke.mockResolvedValueOnce({
      data: {
        isEmergency: true,
        emergencyDetected: true,
        redFlags: ['Blurred Vision (Kutoona Vizuri)'],
        response: 'CLINICAL EMERGENCY: Proceed immediately to nearest healthcare facility.',
      },
      error: null,
    });

    const res = await client.ai.askClinicalQuestion('I have blurred vision');
    expect(res.emergencyDetected).toBe(true);
    expect(res.response).toContain('CLINICAL EMERGENCY');
  });

  it('invokeClinicalAI fallback never returns risk_level: low', async () => {
    mockFunctionsInvoke.mockResolvedValueOnce({ data: null, error: new Error('Edge unavailable') });
    const res = await client.invokeClinicalAI('test');
    expect(res.risk_level).toBe('high');
  });

  it('logout clears localStorage outbox to prevent cross-account replay', async () => {
    localStorage.setItem('totoafya_live_mutation_outbox', JSON.stringify([{ client_mutation_id: 'mut-1' }]));
    await client.auth.logout();
    expect(mockSignOut).toHaveBeenCalled();
    expect(JSON.parse(localStorage.getItem('totoafya_live_mutation_outbox') || '[]')).toHaveLength(0);
  });

  it('redactPII recursively strips nested PII in objects and arrays', () => {
    const { sanitizedPrompt, sanitizedContext } = redactPII('Call me on 0712345678 id 12345678', {
      mother: {
        full_name: 'Jane Wanjiku',
        phone: '+254712345678',
        national_id: '12345678',
      },
      children: [{ full_name: 'Baby A', age_months: 6 }],
    });

    expect(sanitizedPrompt).not.toContain('0712345678');
    expect(sanitizedPrompt).not.toContain('12345678');
    expect(sanitizedContext.mother.full_name).toBe('tok_m_name_3108');
    expect(sanitizedContext.mother.phone).toBe('tok_m_phone_9832');
    expect(sanitizedContext.mother.national_id).toBe('tok_m_id_7411');
    expect(sanitizedContext.children[0].full_name).toBe('tok_m_name_3108');
    expect(sanitizedContext.children[0].age_months).toBe(6);
  });

  it('signUpMother fails closed before creating an Auth user or inserting a mother record', async () => {
    const mockSignUp = vi.fn();
    (client as any).supabase.auth.signUp = mockSignUp;

    await expect(
      client.auth.signUpMother('12345678', '123456', { full_name: 'Test Mother' })
    ).rejects.toThrow(/temporarily paused/i);

    expect(mockSignUp).not.toHaveBeenCalled();
    expect(mockFrom).not.toHaveBeenCalled();
  });
});
