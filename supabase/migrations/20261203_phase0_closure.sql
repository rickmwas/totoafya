-- =========================================================================
-- TotoAfya Digital — Phase 0 Closure Migration
-- Migration: 20261203_phase0_closure.sql
--
-- Closes:
--   1. Audit trigger coverage on milestones, facilities, and developer_concerns
--      (plus facility_id derivation for facilities and temporary_grants).
--   2. Scopes verify_nurse_pin() rate-limiting per (auth.uid(), email) and
--      enforces nurse ownership so one user cannot DoS-lock another nurse.
-- =========================================================================

CREATE OR REPLACE FUNCTION public.log_clinical_audit_event()
RETURNS TRIGGER AS $$
DECLARE
    v_actor_id UUID;
    v_actor_role TEXT;
    v_facility_id UUID;
    v_record_id UUID;
    v_old_json JSONB;
    v_new_json JSONB;
    v_changed_fields TEXT[] := '{}';
    v_key TEXT;
    v_audit_old JSONB := NULL;
    v_audit_new JSONB := NULL;
BEGIN
    v_actor_id := auth.uid();
    v_actor_role := COALESCE(public.get_user_role()::TEXT, 'system');
    v_facility_id := public.get_user_facility_id();

    IF TG_OP = 'DELETE' THEN
        v_record_id := OLD.id;
        v_old_json := to_jsonb(OLD);
        v_audit_old := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'record_id', v_record_id);
    ELSIF TG_OP = 'INSERT' THEN
        v_record_id := NEW.id;
        v_new_json := to_jsonb(NEW);
        v_audit_new := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'record_id', v_record_id);
    ELSE
        v_record_id := NEW.id;
        v_old_json := to_jsonb(OLD);
        v_new_json := to_jsonb(NEW);
        FOR v_key IN SELECT jsonb_object_keys(v_new_json)
        LOOP
            IF v_key <> 'updated_at' AND (v_old_json -> v_key) IS DISTINCT FROM (v_new_json -> v_key) THEN
                v_changed_fields := array_append(v_changed_fields, v_key);
            END IF;
        END LOOP;
        v_audit_old := jsonb_build_object('table', TG_TABLE_NAME, 'changed_fields', to_jsonb(v_changed_fields));
        v_audit_new := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'changed_fields', to_jsonb(v_changed_fields));
    END IF;

    IF v_facility_id IS NULL THEN
        IF TG_TABLE_NAME = 'facilities' THEN
            v_facility_id := v_record_id;
        ELSIF TG_TABLE_NAME IN ('mothers', 'nurses', 'developer_concerns') THEN
            v_facility_id := COALESCE((v_new_json ->> 'facility_id')::UUID, (v_old_json ->> 'facility_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('children', 'anc_visits', 'ai_alerts') THEN
            SELECT facility_id INTO v_facility_id
            FROM public.mothers
            WHERE id = COALESCE((v_new_json ->> 'mother_id')::UUID, (v_old_json ->> 'mother_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('growth_records', 'immunizations', 'milestones') THEN
            SELECT m.facility_id INTO v_facility_id
            FROM public.children c
            JOIN public.mothers m ON m.id = c.mother_id
            WHERE c.id = COALESCE((v_new_json ->> 'child_id')::UUID, (v_old_json ->> 'child_id')::UUID);
        ELSIF TG_TABLE_NAME = 'temporary_grants' THEN
            SELECT facility_id INTO v_facility_id
            FROM public.mothers
            WHERE id = COALESCE((v_new_json ->> 'record_id')::UUID, (v_old_json ->> 'record_id')::UUID);
        END IF;
    END IF;

    INSERT INTO public.audit_logs (
        operator_id,
        operator_role,
        facility_id,
        action,
        affected_record_id,
        old_value,
        new_value
    ) VALUES (
        v_actor_id,
        v_actor_role,
        v_facility_id,
        UPPER(TG_TABLE_NAME) || '_' || TG_OP,
        v_record_id,
        v_audit_old,
        v_audit_new
    );

    RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_audit_milestones ON public.milestones;
CREATE TRIGGER trg_audit_milestones
    AFTER INSERT OR UPDATE OR DELETE ON public.milestones
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_facilities ON public.facilities;
CREATE TRIGGER trg_audit_facilities
    AFTER INSERT OR UPDATE OR DELETE ON public.facilities
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_developer_concerns ON public.developer_concerns;
CREATE TRIGGER trg_audit_developer_concerns
    AFTER INSERT OR UPDATE OR DELETE ON public.developer_concerns
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();


-- Scope nurse PIN rate-limiting per (caller auth.uid(), email) and verify ownership
CREATE OR REPLACE FUNCTION public.verify_nurse_pin(p_email TEXT, p_pin TEXT)
RETURNS JSONB AS $$
DECLARE
    v_caller_uid UUID;
    v_clean_email TEXT := LOWER(TRIM(COALESCE(p_email, '')));
    v_attempt_key TEXT;
    v_attempt RECORD;
    v_nurse RECORD;
    v_pin_ok BOOLEAN := FALSE;
    v_sha256_pin TEXT;
BEGIN
    v_caller_uid := auth.uid();
    IF v_caller_uid IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF v_clean_email = '' OR NULLIF(TRIM(p_pin), '') IS NULL THEN
        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    v_attempt_key := v_caller_uid::TEXT || ':' || v_clean_email;
    PERFORM pg_advisory_xact_lock(hashtext('nurse_pin:' || v_attempt_key));

    SELECT failed_attempts, locked_until INTO v_attempt
    FROM public.pin_verification_attempts
    WHERE identifier = v_attempt_key;

    IF FOUND AND v_attempt.locked_until IS NOT NULL AND v_attempt.locked_until > NOW() THEN
        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    SELECT id, user_id, email, full_name, role, facility_id, status, pin_code
    INTO v_nurse
    FROM public.nurses
    WHERE LOWER(email) = v_clean_email
      AND status = 'active'
    LIMIT 1;

    -- Prevent one authenticated user from verifying or locking out another nurse's PIN
    IF FOUND AND (v_nurse.user_id IS NULL OR v_nurse.user_id = v_caller_uid) AND v_nurse.pin_code IS NOT NULL THEN
        IF v_nurse.pin_code ~ '^\$2[aby]\$' THEN
            v_pin_ok := (v_nurse.pin_code = crypt(p_pin, v_nurse.pin_code));
        ELSE
            v_sha256_pin := encode(digest(TRIM(p_pin), 'sha256'), 'hex');
            IF v_nurse.pin_code = v_sha256_pin OR v_nurse.pin_code = p_pin THEN
                v_pin_ok := TRUE;
                UPDATE public.nurses
                SET pin_code = crypt(p_pin, gen_salt('bf', 10)),
                    updated_at = NOW()
                WHERE id = v_nurse.id;
            END IF;
        END IF;
    END IF;

    IF NOT v_pin_ok THEN
        INSERT INTO public.pin_verification_attempts (identifier, failed_attempts, locked_until, last_attempt_at)
        VALUES (v_attempt_key, 1, NULL, NOW())
        ON CONFLICT (identifier) DO UPDATE SET
            failed_attempts = CASE
                WHEN pin_verification_attempts.locked_until IS NOT NULL AND pin_verification_attempts.locked_until <= NOW() THEN 1
                ELSE pin_verification_attempts.failed_attempts + 1
            END,
            locked_until = CASE
                WHEN (CASE
                    WHEN pin_verification_attempts.locked_until IS NOT NULL AND pin_verification_attempts.locked_until <= NOW() THEN 1
                    ELSE pin_verification_attempts.failed_attempts + 1
                END) >= 5 THEN NOW() + INTERVAL '15 minutes'
                ELSE NULL
            END,
            last_attempt_at = NOW();

        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    DELETE FROM public.pin_verification_attempts WHERE identifier = v_attempt_key;

    RETURN jsonb_build_object(
        'id', COALESCE(v_nurse.user_id, v_nurse.id),
        'email', v_nurse.email,
        'full_name', v_nurse.full_name,
        'role', v_nurse.role,
        'facility_id', v_nurse.facility_id,
        'nurse_id', v_nurse.id,
        'status', v_nurse.status
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.verify_nurse_pin(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_nurse_pin(TEXT, TEXT) TO authenticated;
