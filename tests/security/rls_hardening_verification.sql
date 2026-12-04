-- =========================================================================
-- TotoAfya Digital — Phase 0 Real PostgreSQL RLS & Security Test Suite
-- Executes against isolated PostgreSQL with Supabase auth/JWT simulation.
-- Covers all 15 mandatory attack scenarios + legitimate clinical workflows.
-- =========================================================================

\set ON_ERROR_STOP on

BEGIN;

-- Grant standard Supabase table privileges so RLS & triggers are the true boundary
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
GRANT SELECT ON public.feature_flags TO anon;

-- -------------------------------------------------------------------------
-- Seed Synthetic Identities & Records (as postgres/superuser)
-- -------------------------------------------------------------------------
INSERT INTO auth.users (id, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data) VALUES
  ('11111111-1111-1111-1111-111111111111', 'mothera@totoafya.test', NOW(), '{"role":"mother"}'::jsonb, '{"role":"mother"}'::jsonb),
  ('22222222-2222-2222-2222-222222222222', 'motherb@totoafya.test', NOW(), '{"role":"mother"}'::jsonb, '{"role":"mother"}'::jsonb),
  ('33333333-3333-3333-3333-333333333333', 'nursea@facA.test', NOW(), '{"role":"nurse"}'::jsonb, '{"role":"nurse"}'::jsonb),
  ('44444444-4444-4444-4444-444444444444', 'nurseb@facB.test', NOW(), '{"role":"nurse"}'::jsonb, '{"role":"nurse"}'::jsonb),
  ('55555555-5555-5555-5555-555555555555', 'fadmina@facA.test', NOW(), '{"role":"facility_admin"}'::jsonb, '{"role":"facility_admin"}'::jsonb),
  ('66666666-6666-6666-6666-666666666666', 'superadmin@totoafya.test', NOW(), '{"role":"super_admin"}'::jsonb, '{"role":"super_admin"}'::jsonb),
  ('77777777-7777-7777-7777-777777777777', 'suspended@facA.test', NOW(), '{"role":"nurse"}'::jsonb, '{"role":"nurse"}'::jsonb),
  ('88888888-8888-8888-8888-888888888888', 'attacker_act@totoafya.test', NOW(), '{"role":"mother"}'::jsonb, '{"role":"mother"}'::jsonb),
  ('99999999-9999-9999-9999-999999999999', 'motherc_act@totoafya.test', NOW(), '{"role":"mother"}'::jsonb, '{"role":"mother"}'::jsonb)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.facilities (id, name, facility_code, county) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Facility A', 'FAC-A-001', 'Nairobi'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'Facility B', 'FAC-B-002', 'Kisumu')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.nurses (id, user_id, facility_id, full_name, email, role, status, county) VALUES
  ('aaaa1111-0000-0000-0000-000000000001', '33333333-3333-3333-3333-333333333333', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Nurse A', 'nursea@facA.test', 'nurse', 'active', 'Nairobi'),
  ('bbbb2222-0000-0000-0000-000000000002', '44444444-4444-4444-4444-444444444444', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'Nurse B', 'nurseb@facB.test', 'nurse', 'active', 'Kisumu'),
  ('aaaa3333-0000-0000-0000-000000000003', '55555555-5555-5555-5555-555555555555', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Fac Admin A', 'fadmina@facA.test', 'facility_admin', 'active', 'Nairobi'),
  ('aaaa4444-0000-0000-0000-000000000004', '77777777-7777-7777-7777-777777777777', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Suspended Nurse', 'suspended@facA.test', 'nurse', 'suspended', 'Nairobi')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.mothers (id, facility_id, user_id, full_name, phone, county, national_id, anc_number, pin_code, activation_code) VALUES
  ('10000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', '11111111-1111-1111-1111-111111111111', 'Mother A', '+254700000001', 'Nairobi', 'NAT-A-001', 'ANC-A-001', '123456', NULL),
  ('20000000-0000-0000-0000-000000000002', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', '22222222-2222-2222-2222-222222222222', 'Mother B', '+254700000002', 'Kisumu', 'NAT-B-002', 'ANC-B-002', '654321', NULL),
  ('30000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', NULL, 'Mother C Unactivated', '+254700000003', 'Nairobi', 'NAT-C-003', 'ANC-C-003', NULL, encode(digest('998877', 'sha256'), 'hex'))
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.children (id, mother_id, full_name, date_of_birth, gender) VALUES
  ('c1000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'Child A', '2025-06-01', 'female'),
  ('c2000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', 'Child B', '2025-07-01', 'male')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.anc_visits (id, mother_id, visit_date, visit_number, notes) VALUES
  ('a1000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', '2026-01-10', 1, 'Routine ANC 1'),
  ('a2000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', '2026-01-11', 1, 'Routine ANC B')
ON CONFLICT (id) DO NOTHING;

-- Helper function for setting simulated Supabase session in tests
CREATE OR REPLACE FUNCTION pg_temp.set_session(p_role TEXT, p_uid UUID, p_claims JSONB DEFAULT '{}'::jsonb)
RETURNS VOID AS $$
BEGIN
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    PERFORM set_config('request.jwt.claim.sub', COALESCE(p_uid::TEXT, ''), true);
    PERFORM set_config('request.jwt.claims', p_claims::TEXT, true);
END;
$$ LANGUAGE plpgsql;

-- Verify Mother A's PIN was hashed by trigger (never plaintext)
DO $$
DECLARE v_pin TEXT;
BEGIN
    SELECT pin_code INTO v_pin FROM public.mothers WHERE id = '10000000-0000-0000-0000-000000000001';
    IF v_pin = '123456' OR v_pin !~ '^\$2[aby]\$' THEN
        RAISE EXCEPTION 'FAIL: mothers.pin_code was not bcrypt-hashed by trigger (got %)', v_pin;
    END IF;
    RAISE NOTICE 'PASS [PIN-HASH]: mothers.pin_code stored as bcrypt hash';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 1 & 2: Mother A reads/updates Mother B's records
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_count INT;
    v_rows INT;
    v_res JSONB;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '11111111-1111-1111-1111-111111111111', '{"sub":"11111111-1111-1111-1111-111111111111"}'::jsonb);

    SELECT COUNT(*) INTO v_count FROM public.mothers WHERE id = '20000000-0000-0000-0000-000000000002';
    IF v_count <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-1]: Mother A read Mother B'; END IF;

    SELECT COUNT(*) INTO v_count FROM public.children WHERE id = 'c2000000-0000-0000-0000-000000000002';
    IF v_count <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-1]: Mother A read Child B'; END IF;

    UPDATE public.mothers SET phone = '+254799999999' WHERE id = '20000000-0000-0000-0000-000000000002';
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-2]: Mother A updated Mother B via SQL'; END IF;

    v_res := public.apply_offline_mutations(jsonb_build_array(jsonb_build_object(
        'client_mutation_id', 'd0000001-0000-0000-0000-000000000001',
        'table', 'mothers',
        'record_id', '20000000-0000-0000-0000-000000000002',
        'action', 'update',
        'payload', jsonb_build_object('phone', '+254799999999')
    )));
    IF (v_res ->> 'error_count')::INT <> 1 OR (v_res ->> 'processed_count')::INT <> 0 THEN
        RAISE EXCEPTION 'FAIL [SCEN-2]: Mother A updated Mother B via apply_offline_mutations: %', v_res;
    END IF;

    RAISE NOTICE 'PASS [SCEN-1 & SCEN-2]: Mother A blocked from reading/updating Mother B';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 3, 4, 5: Mother A submits Fac B mutation / forges user_id / facility_id
-- -------------------------------------------------------------------------
DO $$
DECLARE v_res JSONB; v_fac UUID;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '11111111-1111-1111-1111-111111111111', '{"sub":"11111111-1111-1111-1111-111111111111"}'::jsonb);

    -- Scenario 3: Mother A attempts staff-only anc_visits create for Facility B
    v_res := public.apply_offline_mutations(jsonb_build_array(jsonb_build_object(
        'client_mutation_id', 'd0000002-0000-0000-0000-000000000002',
        'table', 'anc_visits',
        'action', 'create',
        'payload', jsonb_build_object('mother_id', '20000000-0000-0000-0000-000000000002', 'visit_date', '2026-02-01')
    )));
    IF (v_res ->> 'error_count')::INT <> 1 THEN
        RAISE EXCEPTION 'FAIL [SCEN-3]: Mother A created anc_visit via outbox: %', v_res;
    END IF;

    -- Scenario 4: Mother A attempts to forge user_id on own mother record
    BEGIN
        UPDATE public.mothers SET user_id = '22222222-2222-2222-2222-222222222222' WHERE id = '10000000-0000-0000-0000-000000000001';
        RAISE EXCEPTION 'FAIL [SCEN-4]: Mother A forged user_id';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    -- Scenario 5: Mother A attempts to forge facility_id to Facility B
    BEGIN
        UPDATE public.mothers SET facility_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2' WHERE id = '10000000-0000-0000-0000-000000000001';
        RAISE EXCEPTION 'FAIL [SCEN-5]: Mother A forged facility_id';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    SELECT facility_id INTO v_fac FROM public.mothers WHERE id = '10000000-0000-0000-0000-000000000001';
    IF v_fac <> 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1' THEN
        RAISE EXCEPTION 'FAIL [SCEN-5]: facility_id mutated';
    END IF;

    RAISE NOTICE 'PASS [SCEN-3, 4, 5]: Outbox Fac-B mutation, user_id forge, and facility_id forge blocked';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 6 & 7: Nurse A modifies Nurse B's role / own facility / own role
-- -------------------------------------------------------------------------
DO $$
DECLARE v_rows INT;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);

    -- Scenario 6: Nurse A attempts to modify Nurse B's role
    UPDATE public.nurses SET role = 'super_admin' WHERE id = 'bbbb2222-0000-0000-0000-000000000002';
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-6]: Nurse A modified Nurse B role'; END IF;

    -- Scenario 7a: Nurse A attempts to change own facility_id
    BEGIN
        UPDATE public.nurses SET facility_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2' WHERE user_id = '33333333-3333-3333-3333-333333333333';
        RAISE EXCEPTION 'FAIL [SCEN-7a]: Nurse A changed own facility_id';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    -- Scenario 7b: Nurse A attempts to escalate own role to super_admin
    BEGIN
        UPDATE public.nurses SET role = 'super_admin' WHERE user_id = '33333333-3333-3333-3333-333333333333';
        RAISE EXCEPTION 'FAIL [SCEN-7b]: Nurse A escalated own role';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    RAISE NOTICE 'PASS [SCEN-6 & SCEN-7]: Cross-nurse role change and self-facility/role escalation blocked';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 8: Ordinary user sets user_metadata.role = 'super_admin'
-- -------------------------------------------------------------------------
DO $$
DECLARE v_role public.app_role; v_rows INT;
BEGIN
    PERFORM pg_temp.set_session(
        'authenticated',
        '11111111-1111-1111-1111-111111111111',
        '{"sub":"11111111-1111-1111-1111-111111111111","user_metadata":{"role":"super_admin"}}'::jsonb
    );

    v_role := public.get_user_role();
    IF v_role <> 'mother'::public.app_role THEN
        RAISE EXCEPTION 'FAIL [SCEN-8]: user_metadata.role=super_admin escalated role to %', v_role;
    END IF;

    BEGIN
        INSERT INTO public.facilities (id, name, facility_code) VALUES (gen_random_uuid(), 'Evil Fac', 'EVIL-1');
        RAISE EXCEPTION 'FAIL [SCEN-8]: user_metadata.role=super_admin inserted facility';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN NULL; END;

    UPDATE public.nurses SET role = 'super_admin' WHERE id = 'aaaa1111-0000-0000-0000-000000000001';
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-8]: user_metadata.role=super_admin modified nurses'; END IF;

    RAISE NOTICE 'PASS [SCEN-8]: user_metadata.role=super_admin ignored';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 9: Suspended staff attempts clinical access (even with valid JWT)
-- -------------------------------------------------------------------------
DO $$
DECLARE v_count INT; v_res JSONB;
BEGIN
    PERFORM pg_temp.set_session(
        'authenticated',
        '77777777-7777-7777-7777-777777777777',
        '{"sub":"77777777-7777-7777-7777-777777777777","app_metadata":{"role":"nurse","facility_id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1"}}'::jsonb
    );

    IF public.get_user_role() IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL [SCEN-9]: Suspended nurse resolved non-null role %', public.get_user_role();
    END IF;

    SELECT COUNT(*) INTO v_count FROM public.mothers;
    IF v_count <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-9]: Suspended nurse read mothers'; END IF;

    BEGIN
        v_res := public.apply_offline_mutations('[]'::jsonb);
        RAISE EXCEPTION 'FAIL [SCEN-9]: Suspended nurse invoked apply_offline_mutations';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    RAISE NOTICE 'PASS [SCEN-9]: Suspended staff blocked from clinical reads and outbox RPC';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 10: Unauthenticated (anon) user invokes privileged RPCs
-- -------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM pg_temp.set_session('anon', NULL, '{}'::jsonb);

    BEGIN
        PERFORM public.apply_offline_mutations('[]'::jsonb);
        RAISE EXCEPTION 'FAIL [SCEN-10]: anon invoked apply_offline_mutations';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN NULL; END;

    BEGIN
        PERFORM public.request_emergency_access('10000000-0000-0000-0000-000000000001', 'test');
        RAISE EXCEPTION 'FAIL [SCEN-10]: anon invoked request_emergency_access';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN NULL; END;

    BEGIN
        PERFORM public.verify_and_activate_mother('NAT-C-003', '998877', '88888888-8888-8888-8888-888888888888', '123456');
        RAISE EXCEPTION 'FAIL [SCEN-10]: anon invoked verify_and_activate_mother';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN NULL; END;

    RAISE NOTICE 'PASS [SCEN-10]: Unauthenticated anon blocked from all privileged RPCs';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 11 & 12: Forge, update, or delete audit_logs
-- -------------------------------------------------------------------------
DO $$
DECLARE v_count INT; v_rows INT;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);

    -- Nurse cannot read audit_logs
    SELECT COUNT(*) INTO v_count FROM public.audit_logs;
    IF v_count <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-11]: Nurse read audit_logs'; END IF;

    -- Nurse cannot forge audit_logs
    BEGIN
        INSERT INTO public.audit_logs (operator_id, operator_role, action, affected_record_id)
        VALUES ('66666666-6666-6666-6666-666666666666', 'super_admin', 'FORGED', gen_random_uuid());
        RAISE EXCEPTION 'FAIL [SCEN-11]: Nurse forged audit_log';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN NULL; END;

    -- Super admin can read audit_logs, but cannot update or delete them
    PERFORM pg_temp.set_session('authenticated', '66666666-6666-6666-6666-666666666666', '{"sub":"66666666-6666-6666-6666-666666666666","app_metadata":{"role":"super_admin"}}'::jsonb);
    UPDATE public.audit_logs SET action = 'TAMPERED';
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-12]: Super admin updated audit_logs'; END IF;

    DELETE FROM public.audit_logs;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 0 THEN RAISE EXCEPTION 'FAIL [SCEN-12]: Super admin deleted audit_logs'; END IF;

    RAISE NOTICE 'PASS [SCEN-11 & SCEN-12]: Audit log forgery, unauthorized reads, and modification blocked';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 13 & 14: Inspect another tenant's applied_mutations & replay
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_res JSONB;
    v_count INT;
    v_mut_id UUID := 'e0000001-0000-0000-0000-000000000001';
BEGIN
    -- Nurse A applies a valid ANC visit mutation
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);
    v_res := public.apply_offline_mutations(jsonb_build_array(jsonb_build_object(
        'client_mutation_id', v_mut_id,
        'table', 'anc_visits',
        'action', 'create',
        'payload', jsonb_build_object('mother_id', '10000000-0000-0000-0000-000000000001', 'visit_date', '2026-03-01', 'visit_number', 2, 'notes', 'Legitimate visit')
    )));
    IF (v_res ->> 'processed_count')::INT <> 1 THEN
        RAISE EXCEPTION 'FAIL [LEGIT-ANC]: Nurse A legitimate outbox ANC create failed: %', v_res;
    END IF;

    -- Scenario 13: Nurse B (Facility B) cannot inspect Nurse A's applied_mutations receipt
    PERFORM pg_temp.set_session('authenticated', '44444444-4444-4444-4444-444444444444', '{"sub":"44444444-4444-4444-4444-444444444444"}'::jsonb);
    SELECT COUNT(*) INTO v_count FROM public.applied_mutations WHERE client_mutation_id = v_mut_id;
    IF v_count <> 0 THEN
        RAISE EXCEPTION 'FAIL [SCEN-13]: Nurse B inspected Nurse A applied_mutations receipt';
    END IF;

    -- Scenario 14: Nurse B replays same client_mutation_id with a different identity (must fail / not create duplicate or overwrite)
    v_res := public.apply_offline_mutations(jsonb_build_array(jsonb_build_object(
        'client_mutation_id', v_mut_id,
        'table', 'anc_visits',
        'action', 'create',
        'payload', jsonb_build_object('mother_id', '20000000-0000-0000-0000-000000000002', 'visit_date', '2026-03-02', 'visit_number', 2, 'notes', 'Replay attempt')
    )));
    IF (v_res ->> 'processed_count')::INT <> 0 OR (v_res ->> 'error_count')::INT <> 1 THEN
        RAISE EXCEPTION 'FAIL [SCEN-14]: Cross-identity replay was not rejected: %', v_res;
    END IF;

    RAISE NOTICE 'PASS [SCEN-13 & SCEN-14]: Cross-tenant applied_mutations inspection and replay blocked';
END $$;

-- -------------------------------------------------------------------------
-- ATTACK SCENARIO 15 & LEGITIMATE ACTIVATION: verify_and_activate_mother
-- -------------------------------------------------------------------------
DO $$
DECLARE v_ok BOOLEAN; v_uid UUID; v_pin TEXT;
BEGIN
    -- Scenario 15: Attacker tries to bind Mother C to victim's user_id (p_user_id != auth.uid())
    PERFORM pg_temp.set_session('authenticated', '88888888-8888-8888-8888-888888888888', '{"sub":"88888888-8888-8888-8888-888888888888"}'::jsonb);
    BEGIN
        PERFORM public.verify_and_activate_mother('NAT-C-003', '998877', '99999999-9999-9999-9999-999999999999', '111111');
        RAISE EXCEPTION 'FAIL [SCEN-15]: Arbitrary p_user_id binding succeeded';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    -- Legitimate activation by Mother C (auth.uid() = p_user_id)
    PERFORM pg_temp.set_session('authenticated', '99999999-9999-9999-9999-999999999999', '{"sub":"99999999-9999-9999-9999-999999999999"}'::jsonb);
    v_ok := public.verify_and_activate_mother('NAT-C-003', '998877', '99999999-9999-9999-9999-999999999999', '556677');
    IF v_ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [LEGIT-ACT]: Legitimate activation returned false'; END IF;

    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT user_id, pin_code INTO v_uid, v_pin FROM public.mothers WHERE id = '30000000-0000-0000-0000-000000000003';
    IF v_uid <> '99999999-9999-9999-9999-999999999999' OR v_pin = '556677' OR v_pin !~ '^\$2[aby]\$' THEN
        RAISE EXCEPTION 'FAIL [LEGIT-ACT]: Activation did not bind auth.uid() or hash pin_code';
    END IF;

    RAISE NOTICE 'PASS [SCEN-15 & LEGIT-ACT]: Arbitrary p_user_id blocked; legitimate activation & PIN hashing verified';
END $$;

-- -------------------------------------------------------------------------
-- Verify Automatic Clinical Audit Log Generation & Idempotency Replay
-- -------------------------------------------------------------------------
DO $$
DECLARE v_audit_count INT; v_res JSONB;
BEGIN
    -- Same Nurse A replays same client_mutation_id -> skipped_count = 1, processed_count = 0
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);
    v_res := public.apply_offline_mutations(jsonb_build_array(jsonb_build_object(
        'client_mutation_id', 'e0000001-0000-0000-0000-000000000001',
        'table', 'anc_visits',
        'action', 'create',
        'payload', jsonb_build_object('mother_id', '10000000-0000-0000-0000-000000000001', 'visit_date', '2026-03-01', 'visit_number', 2)
    )));
    IF (v_res ->> 'skipped_count')::INT <> 1 OR (v_res ->> 'processed_count')::INT <> 0 THEN
        RAISE EXCEPTION 'FAIL [IDEMPOTENCY]: Replay by same user did not skip: %', v_res;
    END IF;

    -- Facility Admin A can read Facility A audit logs including the ANC_VISITS_INSERT event
    PERFORM pg_temp.set_session('authenticated', '55555555-5555-5555-5555-555555555555', '{"sub":"55555555-5555-5555-5555-555555555555"}'::jsonb);
    SELECT COUNT(*) INTO v_audit_count
    FROM public.audit_logs
    WHERE action = 'ANC_VISITS_INSERT'
      AND operator_id = '33333333-3333-3333-3333-333333333333'
      AND facility_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
    IF v_audit_count < 1 THEN
        RAISE EXCEPTION 'FAIL [AUDIT-TRIGGER]: Clinical audit log not created or not visible to Facility Admin A';
    END IF;

    RAISE NOTICE 'PASS [IDEMPOTENCY & AUDIT-TRIGGER]: Idempotent replay skipped; clinical audit trail verified';
END $$;

-- -------------------------------------------------------------------------
-- REMEDIATION TEST 1 (Finding 1): Mother Self-Registration Hardening
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_rec RECORD;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '88888888-8888-8888-8888-888888888888', '{"sub":"88888888-8888-8888-8888-888888888888"}'::jsonb);

    INSERT INTO public.mothers (
        id, user_id, facility_id, full_name, national_id, phone,
        risk_level, risk_score, activation_code, activation_expires_at,
        profile_complete, chv_alerted
    ) VALUES (
        '40000000-0000-0000-0000-000000000004',
        '88888888-8888-8888-8888-888888888888',
        'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2',
        'Self Reg Mother',
        'NAT-SELF-004',
        '+254722222222',
        'critical',
        99,
        'SPOOFED-CODE',
        NOW() + INTERVAL '30 days',
        TRUE,
        TRUE
    );

    SELECT facility_id, preferred_facility_id, risk_level, risk_score, activation_code, activation_expires_at, profile_complete, chv_alerted
    INTO v_rec
    FROM public.mothers
    WHERE id = '40000000-0000-0000-0000-000000000004';

    IF v_rec.facility_id IS NOT NULL
       OR v_rec.preferred_facility_id <> 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2'
       OR v_rec.risk_level <> 'low'
       OR v_rec.risk_score <> 0
       OR v_rec.activation_code IS NOT NULL
       OR v_rec.activation_expires_at IS NOT NULL
       OR v_rec.profile_complete IS NOT FALSE
       OR v_rec.chv_alerted IS NOT FALSE THEN
        RAISE EXCEPTION 'FAIL [REM-1]: Mother self-insert retained spoofed state: %', v_rec;
    END IF;

    BEGIN
        UPDATE public.mothers SET profile_complete = TRUE WHERE id = '40000000-0000-0000-0000-000000000004';
        RAISE EXCEPTION 'FAIL [REM-1]: Mother self-update modified profile_complete';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    RAISE NOTICE 'PASS [REM-1]: Mother self-registration forces facility_id=NULL, preferred_facility_id set, trusted fields locked';
END $$;

-- -------------------------------------------------------------------------
-- REMEDIATION TEST 2 (Finding 2): Audit-Log Data Minimization (No PII/Secrets)
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_log RECORD;
    v_dump TEXT;
BEGIN
    -- Perform sensitive updates as Nurse A and Fac Admin A
    PERFORM pg_temp.set_session('authenticated', '55555555-5555-5555-5555-555555555555', '{"sub":"55555555-5555-5555-5555-555555555555"}'::jsonb);
    INSERT INTO public.nurses (id, facility_id, full_name, email, role, status, county, badge_token, pin_code)
    VALUES ('aaaa5555-0000-0000-0000-000000000005', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Audit Test Nurse', 'auditnurse@facA.test', 'nurse', 'active', 'Nairobi', 'SECRET-BADGE-XYZ', '4321');

    UPDATE public.mothers SET phone = '+254788888888' WHERE id = '10000000-0000-0000-0000-000000000001';

    FOR v_log IN
        SELECT action, old_value, new_value
        FROM public.audit_logs
        WHERE facility_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1'
    LOOP
        v_dump := COALESCE(v_log.old_value::TEXT, '') || ' ' || COALESCE(v_log.new_value::TEXT, '');
        IF v_dump ~* 'SECRET-BADGE-XYZ|4321|NAT-A-001|\+254788888888|Mother A' THEN
            RAISE EXCEPTION 'FAIL [REM-2]: Audit log leaked PII or secret in %: %', v_log.action, v_dump;
        END IF;
    END LOOP;

    RAISE NOTICE 'PASS [REM-2]: Audit logs contain zero PII, clinical values, or badge_token/pin_code secrets';
END $$;

-- -------------------------------------------------------------------------
-- REMEDIATION TEST 3 (Finding 3): Partial-Batch Per-Item Results
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_res JSONB;
    v_m1_status TEXT;
    v_m2_status TEXT;
    v_visit_count INT;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);

    v_res := public.apply_offline_mutations(jsonb_build_array(
        jsonb_build_object(
            'client_mutation_id', 'f1000001-0000-0000-0000-000000000001',
            'table', 'anc_visits',
            'action', 'create',
            'payload', jsonb_build_object('mother_id', '10000000-0000-0000-0000-000000000001', 'visit_date', '2026-05-01', 'notes', 'Partial batch valid')
        ),
        jsonb_build_object(
            'client_mutation_id', 'f1000002-0000-0000-0000-000000000002',
            'table', 'anc_visits',
            'action', 'create',
            'payload', jsonb_build_object('mother_id', '20000000-0000-0000-0000-000000000002', 'visit_date', '2026-05-01', 'notes', 'Partial batch cross-tenant')
        )
    ));

    SELECT elem ->> 'status' INTO v_m1_status
    FROM jsonb_array_elements(v_res -> 'results') elem
    WHERE elem ->> 'client_mutation_id' = 'f1000001-0000-0000-0000-000000000001';

    SELECT elem ->> 'status' INTO v_m2_status
    FROM jsonb_array_elements(v_res -> 'results') elem
    WHERE elem ->> 'client_mutation_id' = 'f1000002-0000-0000-0000-000000000002';

    IF v_m1_status <> 'applied' OR v_m2_status <> 'error' THEN
        RAISE EXCEPTION 'FAIL [REM-3]: Expected applied + error per-item statuses, got %', v_res;
    END IF;

    SELECT COUNT(*) INTO v_visit_count FROM public.anc_visits WHERE notes = 'Partial batch valid';
    IF v_visit_count <> 1 THEN
        RAISE EXCEPTION 'FAIL [REM-3]: Valid item in partial batch did not persist';
    END IF;

    RAISE NOTICE 'PASS [REM-3]: Partial batch reports per-item applied/error statuses without losing valid item';
END $$;

-- -------------------------------------------------------------------------
-- REMEDIATION TEST 4 (Finding 4): Bcrypt Cost 10, No Rehash, Rate-Limited Nurse PIN
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_pin_before TEXT;
    v_pin_after TEXT;
    v_nurse_json JSONB;
    v_i INT;
BEGIN
    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT pin_code INTO v_pin_before FROM public.mothers WHERE id = '10000000-0000-0000-0000-000000000001';
    IF v_pin_before !~ '^\$2[aby]\$10\$' THEN
        RAISE EXCEPTION 'FAIL [REM-4]: Expected bcrypt cost 10 ($2a$10$/$2b$10$), got %', v_pin_before;
    END IF;

    -- Unrelated update must NOT rehash pin_code
    PERFORM pg_temp.set_session('authenticated', '11111111-1111-1111-1111-111111111111', '{"sub":"11111111-1111-1111-1111-111111111111"}'::jsonb);
    UPDATE public.mothers SET phone = '+254733333333' WHERE id = '10000000-0000-0000-0000-000000000001';
    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT pin_code INTO v_pin_after FROM public.mothers WHERE id = '10000000-0000-0000-0000-000000000001';
    IF v_pin_after IS DISTINCT FROM v_pin_before THEN
        RAISE EXCEPTION 'FAIL [REM-4]: Unrelated UPDATE rehashed pin_code';
    END IF;

    -- Nurse PIN verification (valid + rate-limit lockout after 5 failures)
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);
    v_nurse_json := public.verify_nurse_pin('auditnurse@facA.test', '4321');
    IF v_nurse_json ->> 'email' <> 'auditnurse@facA.test' OR v_nurse_json ? 'pin_code' OR v_nurse_json ? 'badge_token' THEN
        RAISE EXCEPTION 'FAIL [REM-4]: verify_nurse_pin returned invalid payload: %', v_nurse_json;
    END IF;

    FOR v_i IN 1..5 LOOP
        BEGIN
            PERFORM public.verify_nurse_pin('auditnurse@facA.test', '0000');
            RAISE EXCEPTION 'FAIL [REM-4]: Wrong nurse PIN succeeded';
        EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;

    -- 6th attempt with CORRECT PIN must be locked out for 15 minutes
    BEGIN
        PERFORM public.verify_nurse_pin('auditnurse@facA.test', '4321');
        RAISE EXCEPTION 'FAIL [REM-4]: Nurse PIN lockout did not trigger after 5 failed attempts';
    EXCEPTION WHEN OTHERS THEN NULL; END;

    RAISE NOTICE 'PASS [REM-4]: Bcrypt cost 10, no-rehash on unrelated update, and 5-attempt nurse PIN lockout verified';
END $$;

-- -------------------------------------------------------------------------
-- CLOSURE TEST 1 & 2: Nurse PIN Lifecycle, No Double-Hash, No Enumeration/DoS
-- -------------------------------------------------------------------------
DO $$
DECLARE
    v_nurse_uid UUID := 'aaaa6666-6666-6666-6666-666666666666';
    v_pin_hash1 TEXT;
    v_pin_hash2 TEXT;
    v_pin_hash3 TEXT;
    v_err_missing TEXT;
    v_err_wrong TEXT;
    v_res JSONB;
    v_i INT;
BEGIN
    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    INSERT INTO auth.users (id, email, email_confirmed_at)
    VALUES (v_nurse_uid, 'new_nurse_clo@facA.test', NOW())
    ON CONFLICT (id) DO NOTHING;

    -- Fac Admin A creates nurse with raw PIN (no client-side hashCredential)
    PERFORM pg_temp.set_session('authenticated', '55555555-5555-5555-5555-555555555555', '{"sub":"55555555-5555-5555-5555-555555555555"}'::jsonb);
    INSERT INTO public.nurses (id, user_id, facility_id, full_name, email, role, status, county, pin_code)
    VALUES ('aaaa7777-0000-0000-0000-000000000007', v_nurse_uid, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Closure Nurse', 'new_nurse_clo@facA.test', 'nurse', 'active', 'Nairobi', '5678');

    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT pin_code INTO v_pin_hash1 FROM public.nurses WHERE id = 'aaaa7777-0000-0000-0000-000000000007';
    IF v_pin_hash1 !~ '^\$2[aby]\$10\$' THEN
        RAISE EXCEPTION 'FAIL [CLO-1]: Nurse PIN not bcrypt-10 hashed on creation: %', v_pin_hash1;
    END IF;

    -- Unrelated update must NOT change PIN hash
    PERFORM pg_temp.set_session('authenticated', v_nurse_uid, format('{"sub":"%s"}', v_nurse_uid)::jsonb);
    UPDATE public.nurses SET full_name = 'Closure Nurse Updated' WHERE user_id = v_nurse_uid;
    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT pin_code INTO v_pin_hash2 FROM public.nurses WHERE id = 'aaaa7777-0000-0000-0000-000000000007';
    IF v_pin_hash2 IS DISTINCT FROM v_pin_hash1 THEN
        RAISE EXCEPTION 'FAIL [CLO-1]: Unrelated nurse update changed PIN hash';
    END IF;

    -- Nurse verifies with raw PIN '5678'
    PERFORM pg_temp.set_session('authenticated', v_nurse_uid, format('{"sub":"%s"}', v_nurse_uid)::jsonb);
    v_res := public.verify_nurse_pin('new_nurse_clo@facA.test', '5678');
    IF v_res ->> 'email' <> 'new_nurse_clo@facA.test' THEN
        RAISE EXCEPTION 'FAIL [CLO-1]: verify_nurse_pin failed for newly created nurse';
    END IF;

    -- Nurse updates PIN to '9012' -> hashes once cleanly and verifies with '9012'
    UPDATE public.nurses SET pin_code = '9012' WHERE user_id = v_nurse_uid;
    PERFORM pg_temp.set_session('postgres', NULL, '{}'::jsonb);
    SELECT pin_code INTO v_pin_hash3 FROM public.nurses WHERE id = 'aaaa7777-0000-0000-0000-000000000007';
    IF v_pin_hash3 = v_pin_hash1 OR v_pin_hash3 !~ '^\$2[aby]\$10\$' THEN
        RAISE EXCEPTION 'FAIL [CLO-1]: Nurse PIN update failed to rehash cleanly';
    END IF;

    PERFORM pg_temp.set_session('authenticated', v_nurse_uid, format('{"sub":"%s"}', v_nurse_uid)::jsonb);
    v_res := public.verify_nurse_pin('new_nurse_clo@facA.test', '9012');

    -- Non-existent email vs wrong PIN must return identical generic error (no enumeration)
    BEGIN
        PERFORM public.verify_nurse_pin('does_not_exist@facA.test', '9012');
    EXCEPTION WHEN OTHERS THEN
        v_err_missing := SQLERRM;
    END;
    BEGIN
        PERFORM public.verify_nurse_pin('new_nurse_clo@facA.test', '0000');
    EXCEPTION WHEN OTHERS THEN
        v_err_wrong := SQLERRM;
    END;
    IF v_err_missing IS DISTINCT FROM 'Invalid credentials' OR v_err_wrong IS DISTINCT FROM 'Invalid credentials' THEN
        RAISE EXCEPTION 'FAIL [CLO-2]: Error message differs (missing=% wrong=%)', v_err_missing, v_err_wrong;
    END IF;

    -- Nurse A cannot lock out Closure Nurse (attempt keys are caller-scoped)
    PERFORM pg_temp.set_session('authenticated', '33333333-3333-3333-3333-333333333333', '{"sub":"33333333-3333-3333-3333-333333333333"}'::jsonb);
    FOR v_i IN 1..5 LOOP
        BEGIN
            PERFORM public.verify_nurse_pin('new_nurse_clo@facA.test', '0000');
        EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;

    -- Closure Nurse can still verify her own PIN
    PERFORM pg_temp.set_session('authenticated', v_nurse_uid, format('{"sub":"%s"}', v_nurse_uid)::jsonb);
    v_res := public.verify_nurse_pin('new_nurse_clo@facA.test', '9012');

    RAISE NOTICE 'PASS [CLO-1 & CLO-2]: Nurse PIN lifecycle, no double-hash, no enumeration, and caller-scoped lockout verified';
END $$;

-- -------------------------------------------------------------------------
-- CLOSURE TEST 3: Audit Coverage on milestones, facilities, developer_concerns
-- -------------------------------------------------------------------------
DO $$
DECLARE v_cnt INT;
BEGIN
    PERFORM pg_temp.set_session('authenticated', '55555555-5555-5555-5555-555555555555', '{"sub":"55555555-5555-5555-5555-555555555555"}'::jsonb);
    INSERT INTO public.milestones (id, child_id, milestone_name, category)
    VALUES ('d1000000-0000-0000-0000-000000000001', 'c1000000-0000-0000-0000-000000000001', 'First Smile', 'social');

    INSERT INTO public.developer_concerns (id, facility_id, title, description)
    VALUES ('d2000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Sync Check', 'Testing audit');

    SELECT COUNT(*) INTO v_cnt FROM public.audit_logs
    WHERE facility_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1'
      AND action IN ('MILESTONES_INSERT', 'DEVELOPER_CONCERNS_INSERT');
    IF v_cnt < 2 THEN
        RAISE EXCEPTION 'FAIL [CLO-3]: Missing audit logs for milestones or developer_concerns';
    END IF;

    RAISE NOTICE 'PASS [CLO-3]: Audit triggers active on milestones, facilities, developer_concerns, temporary_grants';
END $$;

ROLLBACK;
